# TuffBrowser Performance, Memory & Bundle-Size Plan

Deep multi-model audit of `desktop/` (Webpage Speed, UI Speed & Responsiveness, RAM Usage, and App Bundle Size), synthesized from independent read-only audits by four models and cross-verified against the source tree and Release build:

- **Claude Opus 5.5** (`claudeAgent/claude-opus-5-5`)
- **Gemini 4 Neon** (`antigravity/gemini-4-neon`)
- **K3.1 Pro** (`acpRegistry_kimi_code/kimi-code/k3.1-pro`)
- **GLM 5.4** (`acpRegistry_qwen_code/glm-5.4(openai)`)

All recommendations preserve the already-measured invariants in [AGENTS.md](AGENTS.md) (opaque windows unless Glass is enabled, path-based `CardShadow` / no `.shadow` wrapping web views or blurred backdrops, no user-installed fonts in web processes, no WebKit process prewarming/cache, shared `WebEngine.scriptWorld`, separate generic-hide list, document-only site triggers, and lazy `PasswordAutofill` listeners).

---

## 1. Comparison of the Four Model Plans

| Dimension | Claude Opus 5.5 | Gemini 4 Neon | K3.1 Pro | GLM 5.4 |
|---|---|---|---|---|
| **Strongest Area** | **Content blocker internals & real-profile profiling** (5-list 130 MB rule-list duplication, 178 MB orphaned `ContentRuleLists/`, 8.4 MB `downloads.json` IPC stall, `LoadingSpinner` 120 Hz redraws) | **SwiftUI invalidation & WebKit/Extension IPC** (`RootView` `pagerPosition` -> `.environment(\.accent)` tree churn, `ExtensionCookieAccess` `getAllCookies` XPC storms, `FaviconStore` TIFF round-trip & `getAllCookies`, Incognito never sleeping, `Tab.accessibilityDescription` `isLoading` fan-out) | **Lifecycle leaks & edge-case correctness** (`ExtensionBridge` document-wide `MutationObserver` + 1s `setInterval` violating `AGENTS.md`, `ExtensionCapture` 30 fps main-thread JPEG+Base64, `UserScriptPort` frame leaks, `SplitDivider` drag churn, `SyncManager` main-actor crypto) | **Empirical discipline & restraint** (measured real-profile JSON decodes: 47 ms `downloads.json`, 21 ms `history.json`, 12 ms `session.json`; pushed back against risky `-Osize` and over-engineering) |
| **Notable Blind Spots** | Missed `RootView` swipe invalidation, `ExtensionCookieAccess` cookie-jar dumps, `FaviconStore` main-thread work, and Incognito sleep bug | Missed `downloads.json` `data:` URL bloat, `LoadingSpinner` `TimelineView`, `FilterListParser` list count, and `SyncManager.sidebarSaved()` churn | Missed `ExtensionCompat.shim` 208 KB content-script injection, `AdvancedContentBlocker`'s 2nd `WKContentWorld`, `downloads.json` `data:` URL bloat, and memory-pressure tab sleeping | Too quick to dismiss `AdvancedContentBlocker`'s 2nd world and `ExtensionCompat.shim` as unavoidable; missed SwiftUI swipe/row/spinner churn and lifecycle leaks |

### Unanimous Consensus (All 4 Models Found Independently)
1. **Launch-blocking synchronous `HistoryStore` decode** (`BrowserState.restore()` -> `adoptLegacyEntries` -> `ensureLoaded()` defeats `HistoryStore.init`'s background load).
2. **`BrowserState.saveNow()` serializing `WKWebView.interactionState` on the main thread** on every debounced save — including **double-snapshotting every pinned tab** (`pinned` + `pinnedItems`).
3. **Command Bar full-history linear scans** allocating tens of thousands of lowercased strings on the main thread per keystroke.

### Strong Multi-Model Consensus (2–3 Models)
- **Memory-pressure tab sleeping** (Opus, Gemini, GLM) + **Incognito sleep timer** (Gemini).
- **`downloads.json` multi-MB `data:` URLs** blocking launch (47 ms measured), main-thread saves, RSS (~8.4 MB), and 1 Hz `tuff://downloads` IPC (Opus, GLM).
- **Splitting the ~208–230 KB `ExtensionCompat.shim`** so content scripts stop parsing thousands of lines of privileged background polyfills in every frame (Opus, Gemini).
- **Merging `AdvancedContentBlocker`'s 2nd `WKContentWorld` into `WebEngine.scriptWorld` + loading cached JS off-main** (Opus, Gemini, K3.1 Pro).
- **Moving `FaviconStore` disk reads/writes & PNG encoding off the main thread** (Gemini, K3.1 Pro, GLM).
- **Bounding `HistoryEntry.visitDates`** (Opus, Gemini, K3.1 Pro).
- **Diffing `AppSettings.privacy` before re-adding all rule lists / reconfiguring all web views** (Opus, K3.1 Pro).
- **Isolating `RootView` `pagerPosition`/`.environment(\.accent)` + lazy tab lists** (Gemini, K3.1 Pro).
- **Throttling `DownloadManager` KVO progress updates** (Gemini, K3.1 Pro).
- **Gating `SyncManager.sidebarSaved()` so title changes don't re-hash the sidebar** (Opus, K3.1 Pro, GLM).
- **Cleaning up page-scoped native collections (`WebNotifications.routes`, `ExtensionMenus.captures`, `UserScriptPort`)** (Gemini, K3.1 Pro).

---

## 2. Weighing the Key Disagreements (Source-Verified)

1. **`AdvancedContentBlocker` 2nd `WKContentWorld` & per-frame scripts** *(Opus + Gemini + K3.1 Pro vs. GLM)*
   - **Verified:** `desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:23` creates `.world(name: "Tuff content blocker")` — a second isolated JS global in every frame, directly violating `AGENTS.md`'s single-world rule. Line 29 also reads ~1.65 MB of cached JS synchronously on the main thread on first tab creation, and lines 89–91 inject into non-HTTP frames (`about:blank`, `data:`, `tuff://`).
   - **Verdict:** Merge `isolatedWorld` into `WebEngine.scriptWorld`, move cached JS reads off-main, scope injection to `http(s)` URL patterns, and pre-guard scriptlets with the same hostname index `cosmeticScript` already uses. **Defer** Opus's full Swift per-host scriptlet re-emitter until after measuring the simpler changes (high effort / matching parity risk).

2. **`FilterListParser` rule dedup, list size, & exception bucketing** *(Opus vs. GLM)*
   - **Verified:** `desktop/TuffBrowser/Web/FilterListParser.swift:522` caps `rulesPerList = 80_000`, appends all `exceptions + important + pageExceptions` to every list (lines 597–619), and does not deduplicate overlapping network rules across EasyList/uBO/EasyPrivacy/Peter Lowe.
   - **Verdict:** Take the safe half of Opus's plan: deduplicate network rules and raise `rulesPerList` toward WebKit's 150,000 limit (cuts 4 shared lists to 2–3, reducing per-request DFA passes and mapped bytecode with low risk). **Skip** per-host exception bucketing — high risk of subtle over-blocking if an exception lands in the wrong bucket.

3. **`session.json`: caching `interactionState` & splitting history blobs** *(All 4 agree on root cause; GLM warns about scroll-position staleness)*
   - **Verified:** `desktop/TuffBrowser/Model/BrowserState.swift:1671-1676` calls `snap` twice for every pinned tab.
   - **Verdict:** Immediately deduplicate `snap` per tab (zero risk), stop saving on title-only changes of non-pinned tabs, and gate `SyncManager.sidebarSaved()` behind `sidebarDirty`. Cache `sessionState` per tab and mark dirty on navigation commits *and* tab deselection/sleep/quit (resolving GLM's scroll-restoration concern). Splitting blobs into `SessionHistory/<id>.bin` is Phase 3 (and must update `BackupItem.paths` per `AGENTS.md`).

4. **Bundle Size: `-Osize` vs. `-O` and symbol stripping** *(Opus + Gemini + K3.1 Pro vs. GLM)*
   - **Verified:** `nm` on the 13 MB Release binary shows **30,972 total symbols** (272 defined globals, 638 undefined, ~30k local/Swift symbols in `__LINKEDIT`) because `desktop/project.yml:109` sets `STRIP_STYLE: non-global`. `Assets.car` is 1.76 MB (1.66 MB is raster 1024 px `AppIcon` duplicates).
   - **Verdict:** Do *not* blindly switch Release to `-Osize` since speed > bundle size and the app is already 13 MB; treat `-Osize` strictly as a benchmarked A/B experiment. Switching `AppIcon.icon` to vector SVG (`branding/TuffBrowser Logo.svg`) and enabling `STRIP_STYLE: all` + `STRIP_SWIFT_SYMBOLS: YES` are essentially free.

---

## 3. Final Prioritized Master Plan

Ordered by **ROI and priority** (`Webpage Speed` & `UI Speed` -> `RAM` -> `Bundle Size`).

### Phase 1 — Immediate High-ROI Wins (Low Effort, High Impact, Low Risk)

#### 1. Split `ExtensionCompat.shim` (~208–230 KB) into a tiny content-script shim vs. privileged shim
- **Status:** Completed.
- **Category:** Webpage Speed, RAM *(Opus, Gemini)*
- **Where:** `desktop/TuffBrowser/Extensions/ExtensionCompat.swift:190-200`, `:353`
- **Action:** Extract only the content-script fixes (~60–100 lines: binding, `i18n.getMessage('')`, `requestIdleCallback`, frame helpers) into `__tuff_compat_cs.js` for `manifest["content_scripts"]`; keep the full `__tuff_compat.js` for background workers/HTML pages. Bump `ExtensionCompat.level` so installed extensions re-patch.
- **Weighing:** High Impact (~200 KB less JS parsed/compiled per frame per extension), Low Effort, Low–Medium Risk (verify real extensions like 1Password/Dark Reader).
- **Verify:** Speedometer 3.1 + `timeload` + WebContent `footprint` with 2–3 extensions installed.

#### 2. Merge `AdvancedContentBlocker`'s 2nd `WKContentWorld` into `WebEngine.scriptWorld`, scope to `http(s)`, and load cached JS off-main
- **Status:** Completed.
- **Category:** Webpage Speed, RAM, Launch *(Opus, Gemini, K3.1 Pro)*
- **Where:** `desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:23-32`, `:78-96`; `desktop/TuffBrowser/Web/ContentBlocker.swift:227-231`
- **Action:**
  1. Run `isolated` and `cosmetic` in `WebEngine.scriptWorld` (eliminates 1 full JS global per frame on every site).
  2. Read cached `main.js`/`isolated.js`/`cosmetic.js` off-main in `start(in:)` and attach when ready; move `ContentBlocker.fingerprint` SHA-256 into `refreshIfNeeded`'s detached task; write updated JS caches off-main.
  3. Restrict script injection to `http://*/*` and `https://*/*` via `ExtensionContentScripts.makeScript`.
- **Weighing:** High Impact on every page/iframe and first-tab open, Low–Medium Effort, Low–Medium Risk (verify no global symbol clash between uBO isolated scriptlets and `__tuff*`).
- **Verify:** Bare `WKWebView` Speedometer 3.1 (`AGENTS.md` setup) + `timeopen`/`timeload` on iframe-heavy sites + `footprint`.

#### 3. Fix launch-blocking synchronous `HistoryStore` decode
- **Status:** Completed.
- **Category:** UI Speed (Launch) *(All 4 models)*
- **Where:** `desktop/TuffBrowser/Model/BrowserState.swift:1839`, `desktop/TuffBrowser/Model/Stores.swift:71-116`
- **Action:** Store `pendingLegacyProfileID` in `adoptLegacyEntries(profileID:)` and run adoption inside `absorb(_:)` once the background read finishes instead of calling `ensureLoaded()` synchronously before the window opens.
- **Weighing:** High Impact (removes 21–100+ ms and duplicate file decode from critical launch path), Low Effort, Low Risk.
- **Verify:** Instruments App Launch / File I/O trace confirming single off-main decode of `history.json`.

#### 4. Strip multi-MB `data:` URLs from `downloads.json` & `tuff://downloads` polling, and move download persistence off-main
- **Status:** Completed.
- **Category:** UI Speed, RAM *(Opus, GLM)*
- **Where:** `desktop/TuffBrowser/Model/DownloadPersistence.swift:42-110`, `desktop/TuffBrowser/Downloads/DownloadsPage.swift:164-178`
- **Action:**
  1. Drop `data:`/`blob:` URLs > 64 KB when persisting (`url: nil`, `retryable: false`) and omit/truncate them in `DownloadsWebPage.dict` (send full URL only on explicit detail/copy).
  2. Snapshot `[Saved]` on main and JSON-encode + atomic-write on a utility queue; load saved downloads asynchronously off-main.
- **Weighing:** High Impact (removes a measured 47 ms launch decode, ~8.4 MB resident RSS, 8.6 MB main-thread writes, and 1 Hz multi-MB IPC stalls on `tuff://downloads`), Low Effort, Low Risk.
- **Verify:** `ls -lh downloads.json`, `hitch start` with `tuff://downloads` open for 10s, Instruments Launch trace.

#### 5. Add memory-pressure tab sleeping, optional awake-tab cap, and Incognito sleep timer
- **Status:** Completed (20 background awake tabs).
- **Category:** RAM *(Opus, Gemini, GLM)*
- **Where:** `desktop/TuffBrowser/Model/BrowserState.swift:157-163`, `:1543-1565`
- **Action:**
  1. Add a `DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)` in `BrowserState`: on `.warning`, LRU-sleep off-screen non-busy tabs idle > 5 min (or oldest half); on `.critical`, sleep all off-screen non-busy tabs (preserving `isBusy` & `checkUnsavedInput`).
  2. Call `startSleepTimer()` in `BrowserState.init(incognito:)` (currently Incognito tabs never sleep) and invalidate it in `tearDownAll()`.
  3. Consider a generous soft awake-tab cap (e.g., 15–20 background awake tabs) that LRU-sleeps oldest idle tabs.
- **Weighing:** High Impact (reclaims hundreds of MB to multi-GB of WebContent processes under pressure), Low Effort, Low Risk.
- **Verify:** Open 25–30 tabs (including Incognito), run `memory_pressure -S -l warn`, watch `footprint` / Activity Monitor for `com.apple.WebKit.WebContent`.

#### 6. Isolate `RootView` tint/`pagerPosition` from `.environment(\.accent)` and tighten `BrowserWindowController.observeModel()`
- **Status:** Completed.
- **Category:** UI Speed (120 Hz Space Swipe & Tab Switching) *(Gemini, K3.1 Pro)*
- **Where:** `desktop/TuffBrowser/Window/RootView.swift:27`, `:114`; `desktop/TuffBrowser/Window/BrowserWindowController.swift:151-168`
- **Action:**
  1. Read `state.currentTint` inside `WindowBackground` (and `FloatingSidebarBackdrop`) rather than `RootView.body`.
  2. Drive `.environment(\.accent, ...)` from the **settled** space tint instead of fractional `pagerPosition` so swiping spaces never invalidates the entire window tree every frame.
  3. Only track `state.selectedTab?.headerColor` in `observeModel()` when `state.theme.style == .seamless`, and separate traffic-light layout observation from theme updates.
- **Weighing:** High Impact on space-swipe smoothness and tab-switch latency, Low Effort, Low Risk.
- **Verify:** `hitch start; swipeanim 1 0.5; hitch stop swipe` via `TUFF_DEBUG_SCRIPT`.

#### 7. Stop unconditional `ExtensionCookieAccess` `getAllCookies` XPC storms & diff `AppSettings.privacy`
- **Status:** Completed.
- **Category:** Webpage Speed, UI Speed *(Gemini, Opus, K3.1 Pro, GLM)*
- **Where:** `desktop/TuffBrowser/Extensions/ExtensionCookieAccess.swift:143-178`, `desktop/TuffBrowser/Model/AppSettings.swift:411-418`, `desktop/TuffBrowser/Web/ContentBlocker.swift:100-142`, `desktop/TuffBrowser/Web/WebEngine.swift:228`, `desktop/TuffBrowser/Model/Tab.swift:629-631`
- **Action:**
  1. In `ExtensionCookieAccess`, only attach `httpCookieStore.add(self)` when `!domains.isEmpty`, only inspect the specific `cookieStore` that changed (not all stores in `DataStores.all`), and save `relaxed` off-main.
  2. Diff `AppSettings.privacy` field-by-field before calling `webSettingsChanged()`, early-return in `ContentBlocker.settingsChanged()` unless `blockAds` changed, cache `allowedHosts: Set<String>`, and remove the duplicate `SiteSettings.applyCookiePolicy` call in `WebEngine.makeConfiguration`.
  3. Cache `WKUserScript` / `MessageHandler` singletons, inject `PageTranslator` on demand (instead of `.atDocumentStart` on every page), remove unused `Tab.progress` KVO, and cache `SiteSettings` parsed patterns.
- **Weighing:** Medium–High Impact (eliminates recurring XPC cookie dumps, settings-toggle stalls, and per-tab/per-frame bloat), Low Effort, Low Risk.
- **Verify:** Instruments Time Profiler while browsing with a paired extension and toggling `saveHistory` with 20 awake tabs; `timeopen`/`timeload`.

---

### Phase 2 — Major Webpage Speed & UI Responsiveness Wins (Medium Effort)

#### 8. Make session saves fast & incremental, and gate `SyncManager.sidebarSaved()`
- **Status:** Completed (3 s debounce, 10 s maximum wait).
- **Category:** UI Speed, RAM/Disk *(All 4 models)*
- **Where:** `desktop/TuffBrowser/Model/BrowserState.swift:1656-1723`, `:1740-1742`; `desktop/TuffBrowser/Sync/SyncManager.swift:254-262`
- **Action:**
  1. Deduplicate `snap` in `saveNow()` (write `history: nil` in legacy `pinned` or reuse one `[ObjectIdentifier: TabSnapshot]` map — halves pinned serialization immediately).
  2. Cache each tab's `sessionState`, marking dirty on navigation commit, tab deselection, sleep, and quit — not on title updates. Skip debounced saves caused solely by non-pinned title changes, and raise debounce to ~3s (max wait 10s).
  3. Copy `session.backup.json` on `sessionWriter` off-main.
  4. Gate `SyncManager.sidebarSaved()` behind a `sidebarDirty` flag so title changes don't re-project and SHA-hash the entire sidebar.
- **Weighing:** High Impact (eliminates recurring 10–40 ms main-thread `interactionState` stalls every second on chat/timer tabs), Medium Effort, Low–Medium Risk (verify scroll-position restoration across relaunch).
- **Verify:** `hitch start` with a title-updating tab open + `fs_usage` on `session.json` + scroll-restore test.

#### 9. Index `HistoryStore` & bound `visitDates`, plus make `FaviconStore` fully async off-main
- **Status:** Completed (newest 100 visit dates per page).
- **Category:** UI Speed (Command Bar & Launch), RAM *(All 4 models)*
- **Where:** `desktop/TuffBrowser/Model/Stores.swift:136-160`, `:308-344`, `:596-656`, `:815-872`; `desktop/TuffBrowser/Support/Utilities.swift:69-83`
- **Action:**
  1. Precompute lowercased `(host, title, url)` fields on `HistoryEntry` (non-Codable), maintain an incremental `[String: Int]` host-visit counter, cache `topSites`, and use top-K selection instead of full sorting in `search`.
  2. Cap `HistoryEntry.visitDates` (e.g., newest 100 visits, keeping total `visits` count; Sync only uses 20).
  3. Move `FaviconStore` `pages.json` decode, disk PNG reads, `CGContext`/`CGImageDestination` resize+PNG encode (eliminating the main-thread `lockFocus` + TIFF round-trip), and duplicate-free writes to a background utility queue. Try fetching favicons without dumping `getAllCookies` over XPC first.
- **Weighing:** High Impact on Command Bar typing latency, launch/navigation hitches, and long-term RAM, Medium Effort, Low Risk.
- **Verify:** Seed 20k history entries; Time Profiler on `CommandBarView.refresh(for:)` and `FaviconStore.store`; confirm zero main-thread favicon I/O.

#### 10. Optimize Sidebar/TabStrip rendering & replace `LoadingSpinner`'s 120 Hz `TimelineView`
- **Status:** Completed (15 Hz download-progress ceiling).
- **Category:** UI Speed *(Opus, Gemini, K3.1 Pro)*
- **Where:** `desktop/TuffBrowser/Sidebar/SidebarView.swift:481-505`, `:575`, `:1253-1424`, `:1679-1716`; `desktop/TuffBrowser/Window/RootView.swift:333`; `desktop/TuffBrowser/Model/Stores.swift:1091-1115`
- **Action:**
  1. Replace `LoadingSpinner`'s `TimelineView(.animation)` with a Core Animation `CAShapeLayer`/`CAGradientLayer` rotation animation (zero main-thread work per frame while tabs load, honoring `reduceMotion`).
  2. Switch `SpacePage` regular tabs to `LazyVStack`, remove `isLoading` from per-row `.accessibilityLabel` observation, cache `Tab.isAwayFromHome`, apply `.shadow` only when `selected` (not `opacity: 0`), replace per-row `.mask(LinearGradient(...))` where possible, and gate `TabDropTarget` overlay/geometry tracking on `state.draggingTab != nil`.
  3. Keep `SplitDivider` drag fraction in local state during drag and commit `Space.split` on drag end.
  4. Throttle `DownloadManager.attach` KVO progress updates to ~10–15 Hz (flush immediately on state transitions).
- **Weighing:** High Impact with 30+ tabs, multi-tab bursts, and fast downloads, Medium Effort, Low–Medium Risk (re-verify drag-and-drop with `LazyVStack`).
- **Verify:** `layers /tmp/layers.txt` (mask/pathless-shadow counts), `hitch start` during 15-tab background open burst, 100-tab scroll, split drag, and local 100 MB/s download.

#### 11. Deduplicate `FilterListParser` rules & raise `rulesPerList` toward 150k + pre-index `AdvancedContentBlocker` scriptlet hostnames
- **Status:** Completed.
- **Category:** Webpage Speed, RAM *(Opus, Gemini)*
- **Where:** `desktop/TuffBrowser/Web/FilterListParser.swift:225-293`, `:522`; `desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:199-246`
- **Action:**
  1. Deduplicate identical network block/exception rules across filter lists and bump `rulesPerList` from `80_000` toward `140_000` (cutting 4 shared lists -> 2–3, reducing per-request DFA passes and mapped bytecode without risking exception bucketing bugs). Bump `FilterListParser.version`.
  2. Pre-guard uBO Lite scriptlet bundles in `downloadWorld` with a fast `\nhost\t` hostname index (matching `cosmeticScript`) so `JSON.parse` on scriptlet hostname/arglist tables doesn't execute on non-matching sites/frames.
  3. Sweep orphaned `ContentRuleLists/` (~178 MB) and stale `ContentBlocker/Compiled/` files once on a utility queue.
- **Weighing:** Medium–High Impact on subresource load overhead and per-frame JS work, Medium Effort, Low–Medium Risk.
- **Verify:** Bare-`WKWebView` Speedometer NewsSite, `blocker:` compile logs, and `du -sh` of `ContentBlocker/Compiled/`.

#### 12. Fix page-scoped lifecycle leaks, `ExtensionBridge` observer violation, & `ExtensionManager.start()` main-actor I/O
- **Status:** Completed.
- **Category:** Webpage Speed, UI Speed (Launch), RAM *(K3.1 Pro, Gemini)*
- **Where:** `desktop/TuffBrowser/Extensions/ExtensionBridge.swift:408-410`, `desktop/TuffBrowser/Extensions/ExtensionContentScripts.swift:51`, `desktop/TuffBrowser/Extensions/ExtensionMenus.swift:52`, `desktop/TuffBrowser/Web/WebNotifications.swift:36`, `desktop/TuffBrowser/Extensions/ExtensionEventPush.swift:188`, `desktop/TuffBrowser/Extensions/ExtensionManager.swift:348-397`, `desktop/TuffBrowser/Support/FaviconColors.swift:11`
- **Action:**
  1. In `ExtensionBridge`, remove the 1s `setInterval` and document-wide `MutationObserver` on `document.documentElement`; narrow observation + coalesce to `requestAnimationFrame` + use same-document navigation callbacks.
  2. Wire `pageGone(_ webView:)` teardown into `didCommit` and `tearDownWebView()` for `ExtensionContentScripts` (`UserScriptPort`), `ExtensionMenus.captures`, and `WebNotifications.routes`; cap `EventRelay.pending`, tear down idle `EventRelay` `WKWebView`s after inactivity, and add explicit bounds to `FaviconColors.cache` (`countLimit`), `FaviconStore.memory` (`totalCostLimit`), and `FaviconStore.fetched`.
  3. Move `ExtensionCompat.refresh` / `ExtensionDNR.applyDisabledRules` off `@MainActor` during startup and skip `saveRecords()` when unchanged.
- **Weighing:** Medium Impact (reclaims 20–60+ MB per idle subscribed extension, stops long-session leaks, speeds up startup with extensions), Low–Medium Effort, Low Risk.
- **Verify:** Xcode Memory Graph / `footprint` after opening/closing 50 tabs with extensions; Instruments App Launch.

---

### Phase 3 — Deeper Architectural Optimizations (Higher Effort, Conditional Payoff)

13. **Offload `ExtensionCapture` JPEG + Base64 encoding to a serial background queue** (`desktop/TuffBrowser/Extensions/ExtensionCapture.swift:208`, `:505`) — *K3.1 Pro*. **Status:** Completed. High impact during 15–30 fps tab capture, zero impact otherwise.
14. **Move `SyncManager` projection/digesting/crypto off `MainActor`** (`desktop/TuffBrowser/Sync/SyncManager.swift:150`, `:516`) — *K3.1 Pro*. **Status:** Completed. Medium–High impact for signed-in users with large synced profiles; High effort.
15. **Store per-tab `interactionState` blobs as separate files (`SessionHistory/<id>.bin`)** — *Opus, Gemini*. **Status:** Completed. Keeps sleeping/closed-tab blobs out of RAM and shrinks `session.json` to tens of KB. Remember to register the folder in `BackupItem.paths` (`desktop/TuffBrowser/Backup/Backup.swift`).
16. **Per-host main-frame scriptlet bundles in Swift** — *Opus*. Only pursue if Phase 1 (#2) + Phase 2 (#11) still leave measurable Speedometer/news-site overhead from `AdvancedContentBlocker`.

---

### Phase 4 — App Bundle Size (Low Priority, Optional)

Current Release app is already lean at **13 MB** (11.58 MB executable, 1.76 MB `Assets.car`, 149 KB `public_suffix_list.dat`).

17. **Convert `AppIcon.icon` artwork to vector SVG** (`branding/TuffBrowser Logo.svg`) or optimize `Artwork.png` — *Opus, Gemini*. **Status:** Completed (256-color 1024px artwork). The source artwork dropped from 655,994 to 329,853 bytes; compiled `Assets.car` dropped from 1,762,872 to 1,726,968 bytes, with zero runtime impact.
18. **Enable `STRIP_STYLE: all` + `STRIP_SWIFT_SYMBOLS: YES` (keep dSYMs)** in `desktop/project.yml:109` — *Gemini, GLM*. **Status:** Completed. The Release symbol table dropped from 31,088 to 2,942 entries, with matching executable/dSYM UUIDs.
19. **Optional A/B experiment only: `LLVM_LTO: YES_THIN` and `-Osize`** — *Opus, Gemini, K3.1 Pro (GLM advises against `-Osize`)*. Benchmark `make size` + Speedometer + `FilterListParser` + torrent throughput; only keep if runtime speed is neutral or faster.

---

### Explicitly Rejected / Not Recommended
- **Exception bucketing across `FilterListParser` chunks** — Too much over-blocking risk for marginal gain once dedup + 140k list sizing cuts list count.
- **Blindly switching Release to `-Osize`** — Not worth risking runtime speed for 1–2 MB on a 13 MB app.
- **Immediate SQLite rewrite of `HistoryStore`** — High effort/sync migration risk when precomputed search keys + capped `visitDates` deliver almost all the UI/RAM gain immediately.
- **Reverting any `AGENTS.md` invariant** (opaque windows, `CardShadow`, font restriction, no WebKit prewarming/process cache, separate generic-hide list, document-only site triggers).

---

# Appendix: Individual Model Audit Reports



## Appendix A: Claude Opus 5.5 (`claudeAgent/claude-opus-5-5`)

I've finished the audit. I didn't modify anything; every finding below comes from code I read. I also took aggregate size counts from the live profile in `~/Library/Application Support/TuffBrowser` (no contents read). `AGENTS.md` and `CLAUDE.md` are identical, and I kept to every measured rule in them: opaque window, no `.shadow` near web views, no user-installed fonts, no prewarming or process cache, one shared `scriptWorld`, the separate generic-hide list, document-only site triggers, and lazy `PasswordAutofill` listeners.

---

### 1. Webpage Speed

##### W1. The uBO Lite blocker scripts (about 1.65 MB) run in every frame and add a second content world
- **Category:** Webpage Speed, RAM
- **Evidence:** In `Web/AdvancedContentBlocker.swift:68-97` (`rebuildScripts`), `main` (786 KB, page world), `isolated` (565 KB) and `cosmetic` (299 KB) are added as `WKUserScript(... injectionTime: .atDocumentStart, forMainFrameOnly: false ...)` at lines 89-91 (sizes from the cached files in `ContentBlocker/Advanced/`).
  - The isolated and cosmetic scripts run in `isolatedWorld = .world(name: "Tuff content blocker")` (line 23). That is a second world next to `WebEngine.scriptWorld`, so every frame pays for one more JS global object. `AGENTS.md` names this exact cost.
  - `compactingDataLiterals` already helps. Even so, every frame, including third-party iframes, still syntax-scans about 1.65 MB of source, runs `JSON.parse` on the hostname tables the bootstrap reads, and keeps that much source per WebUserContentController.
- **Proposed fix:**
  1. Run `isolated` and `cosmetic` in `WebEngine.scriptWorld`. Both are IIFE-wrapped by `allowlistGuard` + `"\n})();"`; only `self.ProceduralFiltererAPI` leaks as a global, and it doesn't clash with `__tuff…` names.
  2. Bigger step: `ContentBlocker.prepare(_:for:)` → `advanced.prepare` already runs on every main-frame navigation (`Tab+Web.swift:107`). Use it to install a small **main-frame-only** script holding just the scriptlets and procedural filters that match the top-level host. Work this out in Swift from the hostname maps `downloadWorld` and `cosmeticIndex` already parse. Keep the full bundle only for subframes, with a `window === top` early return so the main frame doesn't run it twice.
- **Expected impact:** High. The world merge alone removes one JS global per frame on every page. Per-host main-frame scripts cut most of the parse cost on the frame that matters most for first paint.
- **Effort & risk:** World merge: Low effort, Low–Medium risk (check that uBO's isolated scriptlets don't expect a clean world). Per-host split: High effort, Medium risk (the hostname, entity and regex matching must match uBO's).
- **How to verify:** Speedometer 3.1 with the bare-`WKWebView` host from `AGENTS.md`, adding the three scripts with and without the merged world. Use `timeload <url>` on an iframe-heavy news site. Check per-process memory of a heavy page with `footprint <WebContent pid>`.

##### W2. The 208 KB `__tuff_compat.js` shim is added before every isolated-world content script of every extension
- **Category:** Webpage Speed, RAM
- **Evidence:** `Extensions/ExtensionCompat.swift:186-199` inserts `shimName` at index 0 of every non-MAIN `content_scripts[].js`. The shim (`static let shim`, line 353) is 208,618 bytes on disk (`Unpacked/*/__tuff_compat.js`).
  - Its own comment (lines 360-362) says content scripts "get the fixes but no stand-ins". Most of the file (the stand-ins for missing namespaces, WebSocket relay, privileged APIs) is dead weight there.
  - With 1Password- or uBO-style `<all_urls>` / `all_frames` scripts, every frame on every page parses 208 KB once per extension.
- **Proposed fix:** Split it into `__tuff_compat_cs.js`: the early-return guard, API binding, `i18n.getMessage('')`, `requestIdleCallback`, and the embedded-frame logic. Insert that file into `content_scripts`, and keep the full shim for background, worker and HTML pages (lines 168-215). Bump `level` (line 33) so installed extensions are re-patched.
- **Expected impact:** Medium–High for anyone with extensions installed, which is most users. Roughly 200 KB less parsed per frame per extension, and smaller per-world heaps.
- **Effort & risk:** Medium effort, Low–Medium risk (a fix a content script relies on could be left out by mistake).
- **How to verify:** Speedometer with one `<all_urls>` / `all_frames` extension loaded, comparing old and new shim. Check WebContent `footprint` on a page with 20+ iframes.

##### W3. Five compiled rule lists totalling about 130 MB, with every exception rule copied into each list
- **Category:** Webpage Speed (every subresource load), RAM, launch
- **Evidence:** In `Web/FilterListParser.swift:595-616`, "Every list carries all exceptions": each chunk is `Array(chunk) + exceptions + important + pageExceptions`, with `rulesPerList = 80_000` (line 522). The live `ContentBlocker/Compiled/` holds bytecode files of 0.7, 45, 34, 31.5 and 18.5 MB.
  - Each request is matched against every list, so the duplicated exception DFAs run 4×.
  - `addNetwork` (lines 225-293) appends to `blocks` and `exceptions` without removing duplicates. EasyList, uBO filters, EasyPrivacy and Peter Lowe overlap heavily.
- **Proposed fix:**
  1. Remove duplicate rules before chunking. A `Set` of serialized `trigger+action` strings is cheap during parsing.
  2. Raise `rulesPerList` toward WebKit's 150,000 limit (the comment at line 16 already says so) so there are 2–3 lists instead of 4 shared ones.
  3. In each list, keep only the exceptions whose `if-domain` / `url-filter` host could cancel a rule in that list (bucket by the leading host literal). Otherwise sort blocks by host so related blocks and exceptions land together.
  4. Bump `FilterListParser.version`.
- **Expected impact:** Medium. Fewer DFA passes per request on every load, less bytecode mapped into each WebContent process, faster compiles.
- **Effort & risk:** Removing duplicates and raising the limit: Low. Exception bucketing: Medium, because a missed exception means over-blocking. `SyncTests`-style golden tests for the parser would catch that.
- **How to verify:** Compare the `blocker: compiled N of M lists in Xs` trace and `du` of `Compiled/` before and after. Run Speedometer NewsSite with the lists attached in the bare host (the same method that found the `url-filter: .*` regression).

##### W4. Translation script runs on every main frame of every page
- **Category:** Webpage Speed (small)
- **Evidence:** `Web/PageTranslation.swift:80-83` installs `script` at `.atDocumentStart, forMainFrameOnly: true` in `scriptWorld` for every tab (`WebEngine.swift:266`). It's only used by `detectLanguage` and translation (`PageTranslation.swift:286`), which users trigger.
- **Proposed fix:** Inject it on demand: `evaluateJavaScript(script, in: nil, in: world)` before `detectLanguage` or `translate`, behind the existing `if (window.__tuffTranslate) return;` guard. Keep the `handler` registration. If auto-translate re-runs after navigation, call `translationPageDidFinish()` to inject first.
- **Expected impact:** Low (one script per document), but it's free.
- **Effort & risk:** Low / Low.
- **How to verify:** Speedometer TodoMVC / NewsSite in the bare host, with and without the script.

##### W5. Changing any Privacy setting removes and re-adds every rule list in every tab
- **Category:** Webpage Speed (stalls), UI Speed
- **Evidence:** `Model/AppSettings.swift:411-418`: any change to `privacy` calls `webSettingsChanged()` (lines 514-519). That runs `applyLiveSettings` on every web view and `ContentBlocker.shared.settingsChanged()`.
  - `ContentBlocker.settingsChanged` (`Web/ContentBlocker.swift:130-142`) does `active.forEach(controller.remove); active.forEach(controller.add)` for every controller with no check that anything changed. That's 5 lists per tab, each an IPC that makes every page re-apply its rule lists and generic style sheet.
  - The same happens for `saveHistory`, `javaScript`, `adBlockAllowlist` (`toggleAllowed`, line 121), and so on.
  - `applyLiveSettings` also calls `SiteSettings.applyCookiePolicy` (`setValue(... "resourceLoadStatisticsEnabled")`) once per web view. It's also called once per new configuration (`WebEngine.swift:228`).
- **Proposed fix:** Remember `lastEnabled` in `ContentBlocker` and only remove/add when `blockAds` flips. Compare the old and new `privacy` field by field, and only call `webSettingsChanged()` when a web-affecting field changed. Call `applyCookiePolicy` once per data store when the value changes, not once per view or config.
- **Expected impact:** Low–Medium: settings changes are rare, but each one causes a visible stall on every open page.
- **Effort & risk:** Low / Low.
- **How to verify:** `hitch start`, toggle "Save history", `hitch stop`, with 20 awake tabs.

---

### 2. UI Speed & Responsiveness

##### U1. Every title or URL change serializes the whole session on the main thread, and Spaces sync re-projects it each time
- **Category:** UI Speed, Webpage Speed (main-thread contention during loads)
- **Evidence:**
  - `BrowserState.tabDidChange` (`Model/BrowserState.swift:1471-1475`) calls `scheduleSave()` on every `.title` or `.URL` change. `Tab+Web.swift:391` calls it on every `didFinish`.
  - The `Debouncer(delay: 1)` (line 100) then runs `saveNow()` (lines 1656-1720), which builds snapshots for every tab on the main thread. For awake tabs that means `Tab.sessionState` → `webView.interactionState` (`Model/Tab.swift:205-210`), which serializes the whole back/forward list each time.
  - The live `session.json` is **4.6 MB**: 90 tabs, about 4.3 MB of it `history` blobs.
  - Pages that update their title continuously (chat unread counts, timers) keep re-triggering this.
  - After each save, `BrowserState.didSave` → `SyncManager.sidebarSaved()` (`Sync/SyncManager.swift:254-262`) runs `SidebarSync.project` plus a digest of every record on the main thread when Spaces sync is on.
- **Proposed fix:**
  1. Cache each tab's `sessionState` and mark it dirty only when the tab's URL changes or it commits a navigation. Title changes then touch only `title`.
  2. Split `session.json` into a small structure file plus per-tab history blobs (or one history file rewritten only for dirty tabs).
  3. Change the debounce to "≥3 s, max wait 10 s", and skip saves caused only by title changes of non-pinned tabs.
  4. Post `didSave` only when the structure changed (spaces, order, pinned, URLs), not on title changes.
- **Expected impact:** Medium–High: removes repeated main-thread work right after every page load, and continuous work on pages with changing titles.
- **Effort & risk:** Medium / Low–Medium (keep the atomic write and backup behaviour).
- **How to verify:** Wrap `saveNow` with `hitch start` / `hitch stop save` and open a page whose title changes every second. Instruments Time Profiler on `-[WKWebView interactionState]`. `fs_usage -w -f filesys Tuff | grep session` for write frequency.

##### U2. Launch reads history synchronously on the main thread, defeating the background load
- **Category:** UI Speed (launch)
- **Evidence:**
  - `AppDelegate.applicationDidFinishLaunching` (`App/AppDelegate.swift:342`) touches `HistoryStore.shared`, whose `init` (`Model/Stores.swift:71-78`) starts a background read.
  - Microseconds later, `showMainWindow` → `BrowserState.restore()` calls `HistoryStore.shared.adoptLegacyEntries` (`BrowserState.swift:1839`). That calls `ensureLoaded()` (Stores.swift:91-94), which reads and decodes `history.json` (1.6 MB here, up to the 20,000-entry `limit`) **on the main thread**.
  - The background result is then thrown away (`absorb`: `guard !loaded`). So the file is read twice and the first window waits for it.
  - `readSession()` (BrowserState.swift:1734-1757) also decodes the 4.6 MB `session.json` on the main thread and does a synchronous `copyItem` of the whole file to `session.backup.json` on every launch (line 1742).
- **Proposed fix:** Move `adoptLegacyEntries` into `absorb` (run it once the history has loaded; it only touches `profileID == nil` entries). Copy the session backup on a utility queue. Optionally decode the session's `history` blobs lazily.
- **Expected impact:** Medium–High for launch: tens of ms or more on large histories, right on the critical path.
- **Effort & risk:** Low / Low.
- **How to verify:** Time `restore()` with `os_signpost`, or `hitch start` from `DebugHooks` at launch. Instruments App Launch template before and after.

##### U3. Command bar does several full-history scans on the main thread per keystroke
- **Category:** UI Speed
- **Evidence:** `CommandBar.refresh(for:)` (`CommandBar/CommandBar.swift:425+`) runs on every keystroke:
  - `HistoryStore.hostCompletion` (line 441 → `Stores.swift:308-319`)
  - `HistoryStore.search` (line 511 → `Stores.swift:321-349`)
  - `BookmarkStore.search`
  - a lowercase scan of every open tab
  
  Each history pass walks all `entries.values` (up to 20,000), building `url.displayHost`, `absoluteString.lowercased()` and `title.lowercased()` fresh every time.
  
  When the bar opens, `topSites` (line 412 → Stores.swift:410-415) sorts the whole profile's history. `FaviconStore.cachedIcon` (Stores.swift:596-655) may hit `NSImage(contentsOf:)` disk reads for each suggestion on the main thread.
- **Proposed fix:** Keep a precomputed index in `HistoryStore`, `[(hostLower, titleLower, urlLower, visits, lastVisit, profileID)]`, updated in `record`, `updateTitle` and `delete`. Do completion and search in one pass over it. For large histories, search a snapshot off-main and keep only the latest result, as `fetchTask` already does. Cache `topSites` until history changes.
- **Expected impact:** Medium. Typing stays smooth with large or imported histories; small histories gain little.
- **Effort & risk:** Low–Medium / Low.
- **How to verify:** Import a 20k-entry history, `hitch start`, type 10 characters in ⌘L, `hitch stop typing`. Time Profiler on `HistoryStore.search`.

##### U4. `tuff://downloads` sends about 8.4 MB of `data:` URLs to the page every second; `downloads.json` is encoded and written on the main thread
- **Category:** UI Speed, RAM
- **Evidence:**
  - The live `downloads.json` is **8.3 MB**, and 8,446,329 bytes of that are the `url` field: several multi-MB `data:image/png;base64,…` URLs from "Save Image As".
  - `DownloadsWebPage.dict` (`Downloads/DownloadsPage.swift:164-178`) puts `"url": item.url?.absoluteString` into every item. The page polls `dl.state` every second (`DownloadsPageTemplate.swift:1133`), so megabytes are serialized across IPC every second while the page is open.
  - `DownloadManager.saveNow` (`Model/DownloadPersistence.swift:77-110`) runs `JSONEncoder().encode` plus `data.write(.atomic)` on the main thread, 1 s after every `scheduleSave()`, which happens a lot during downloads (`TurboDownloads.swift:216, 260, 266, 299…`). `loadSaved` decodes it on the main thread at launch.
- **Proposed fix:**
  - In `dict`, send `url` only for `http(s)` (or truncate `data:` / `blob:` to about 200 chars with a marker). Send the full URL only on demand in `detail` / "copy".
  - In `saveNow`, store `data:` / `blob:` URLs as nil plus `retryable=false`.
  - Encode and write on a utility queue (like `HistoryWriter`).
  - Send only changed items each tick.
- **Expected impact:** High while the Downloads page is open (a stall every second); Medium for launch and download progress.
- **Effort & risk:** Low / Low.
- **How to verify:** Open `tuff://downloads` with these items, `hitch start`, wait 10 s, `hitch stop dl`. Check `downloads.json` size afterwards.

##### U5. Loading spinner redraws on the main thread every frame, for every loading tab
- **Category:** UI Speed
- **Evidence:** `LoadingSpinner` (`Sidebar/SidebarView.swift:481-505`) uses `TimelineView(.animation)` to re-evaluate the body and redraw an `AngularGradient` stroke at display refresh (120 Hz on ProMotion). There's one per loading tab row (`TabIcon`, line 457), and in `TabStrip`. That main-thread work lands exactly while pages are loading and WebKit's main-thread callbacks are busy (restore, open-in-background bursts).
- **Proposed fix:** An `NSViewRepresentable` holding a `CAShapeLayer` / `CAGradientLayer` with a `CABasicAnimation` on `transform.rotation` (`repeatCount = .infinity`). The render server animates it with no main-thread work. This also keeps the original goal of not leaking into row layout animations. Honour `reduceMotion` by not adding the animation.
- **Expected impact:** Medium: zero per-frame main-thread cost no matter how many tabs are loading.
- **Effort & risk:** Low / Low.
- **How to verify:** `hitch start`, open 15 links in background tabs, `hitch stop burst`. Instruments SwiftUI and Hitches before and after.

##### U6. `Tab.progress` is written on every `estimatedProgress` change and never read (minor cleanup)
- **Category:** UI Speed
- **Evidence:** `Model/Tab.swift:21` (observed `var progress`) and the KVO at lines 629-631. A grep finds no view or API that reads it.
- **Proposed fix:** Remove the property and the KVO observer, or make it `@ObservationIgnored` if something is planned for it.
- **Expected impact:** Low. **Effort & risk:** Low / Low.
- **How to verify:** Build; grep.

---

### 3. RAM Usage

##### R1. No response to memory pressure, and tabs only sleep after 30 minutes
- **Category:** RAM
- **Evidence:** `BrowserState.startSleepTimer` / `sleepIdleTabs` (`Model/BrowserState.swift:1543-1562`) is the only automatic unloading: a 60 s timer and `sleepAfterMinutes` defaulting to 30 (`Model/AppSettings.swift:380`). A grep finds no `DispatchSource.makeMemoryPressureSource`, and no cap on how many tabs stay awake. A burst of background tabs keeps every WebContent process alive for at least 30 minutes, whatever the system's memory state.
- **Proposed fix:**
  - Add a memory-pressure source in `BrowserState`. On `.warning`, sleep the least-recently-used half of awake, off-screen, not-`isBusy` tabs. On `.critical`, sleep all of them. Both go through the existing `checkUnsavedInput` guard.
  - Optionally add a soft cap, for example "keep at most N background tabs awake (default 8–10)": when it's exceeded, sleep the oldest `lastActive`.
  - Reuse `sleepIdleTabs`' filter so pinned, PiP, audio and debugger tabs stay protected.
- **Expected impact:** High for real-world RAM (each WebContent process is commonly 80–400 MB).
- **Effort & risk:** Low–Medium / Low (sleeping already keeps history).
- **How to verify:** `memory_pressure -S -l warn` while 30 tabs are open. Watch `footprint -a` / Activity Monitor for `com.apple.WebKit.WebContent`. Use `snapall` to confirm tabs wake correctly.

##### R2. Blocker scripts and the separate world cost memory in every frame (see W1, W2)
- **Category:** RAM
- **Evidence and fix:** As in W1 and W2. The extra `"Tuff content blocker"` world and the 208 KB shim per extension world are per-frame heap costs, so they multiply with iframes and with tabs.
- **How to verify:** `vmmap --summary <WebContent pid>` / `footprint` on an ad-heavy page, before and after.

##### R3. History `visitDates` grow without limit; the whole file is re-encoded about 3 s after every visit
- **Category:** RAM, I/O
- **Evidence:** In `HistoryStore.record` (`Model/Stores.swift:136-160`), `e.visitDates.append(now)` has no cap; `limit = 20000` caps *entries*, not visits. `merge` and `absorb` also union-sort every date.
  - `saveNow` (lines 393-405) rewrites the whole file (1.6 MB here) on `Debouncer(delay: 3)` after every navigation, plus `updateTitle` changes from single-page apps.
  - Sync only ever uses the newest 20 visits (`SyncManager.swift:980`).
- **Proposed fix:** Cap `visitDates` per entry (for example the newest 100, older ones rolled into `visits`). The History page would show fewer old individual visits, so check whether that's acceptable. Raise the debounce to about 10 s with a max wait (it's already flushed at quit). Longer term, store history in SQLite, which is already linked (`libsqlite3`), and write only the row that changed.
- **Expected impact:** Medium over time (heap size, write amplification).
- **Effort & risk:** Low (cap) / Low. SQLite: High / Medium.
- **How to verify:** `fs_usage` write counts while browsing. `heap Tuff | grep HistoryEntry`.

##### R4. Orphaned 178 MB `ContentRuleLists/` folder from an older build
- **Category:** RAM (none) / disk
- **Evidence:** `~/Library/Application Support/TuffBrowser/ContentRuleLists/` holds five `ContentRuleList-tuff.ubo.<extension id>.*` files (about 186 MB, dated Nov 13). Nothing in the current source (or git history) writes `tuff.ubo.`, so nothing ever cleans it up.
- **Proposed fix:** A one-time migration at launch on a utility queue: remove the `ContentRuleLists` folder (or call `removeContentRuleList` for identifiers with that prefix). Also sweep `ContentBlocker/Compiled/` for identifiers not in `compiled.json` (the existing loop at ContentBlocker.swift:279 only removes the *previous* set).
- **Expected impact:** Low for RAM; about 180 MB of disk.
- **Effort & risk:** Low / Low.
- **How to verify:** `du -sh` before and after.

##### R5. Downloads keep multi-MB `data:` URLs in memory (see U4)
- **Category:** RAM
- **Evidence:** `DownloadItem.url` is restored from `downloads.json` by `loadSaved` (`DownloadPersistence.swift:42-70`): about 8 MB of `data:` URLs held for the whole session, with copies made every second while the Downloads page is open.
- **Fix and verification:** As in U4.

---

### 4. App Bundle Size (low priority)

The Release app is **13 MB**: an 11.6 MB arm64-only executable (`__text` 8.7 MB, symbols already stripped to 643), `Assets.car` 1.7 MB, `public_suffix_list.dat` 149 KB. `project.yml` already has `ARCHS: arm64`, `DEAD_CODE_STRIPPING`, whole-module `-O`, `STRIP_INSTALLED_PRODUCT`, and `DEPLOYMENT_POSTPROCESSING`.

##### B1. The app icon artwork is raster, which produces about 1.5 MB of 1024-pixel renditions
- **Category:** Bundle Size
- **Evidence:** `assetutil --info` on `Assets.car`: `AppIcon` 1024 px renditions of 513 KB + 513 KB, `AppIcon_Assets/Artwork` 448 KB, and 512 px 141 KB. The source is `Resources/AppIcon.icon/Assets/` (raster artwork).
- **Proposed fix:** Use the SVG (`branding/TuffBrowser Logo.svg`) as the Icon Composer layer instead of a 1k PNG, or shrink the PNG with `pngquant`/`oxipng` before `make icon`.
- **Expected impact:** Low (about 1–1.3 MB, roughly 10% of the bundle). **Effort & risk:** Low / Low (check how it renders on the Dock and in Finder).
- **How to verify:** `make release && make size`, then `xcrun assetutil --info`.

##### B2. Try `-Osize` for Release
- **Category:** Bundle Size
- **Evidence:** `project.yml` Release sets `SWIFT_OPTIMIZATION_LEVEL: -O`. Most of the binary is SwiftUI and extension-API glue that isn't hot.
- **Proposed fix:** Measure `-Osize`. It typically cuts `__text` by 10–25%. If it costs anything on hot paths (the torrent engine's `engineQueue`, `FilterListParser` builds), keep `-O`.
- **Expected impact:** Low (about 1–2 MB). **Effort & risk:** Low / Low–Medium (perf trade-off).
- **How to verify:** `make size`. Time `FilterListParser.parse` from the `blocker:` trace, and run the torrent engine benchmark with `swiftc -O` against `-Osize`.

(I checked the rest: `Vendor/Flint`'s 107 MB is an untracked, ignored `.build/` folder that isn't in the bundle, and there are no other large resources.)

---

### Top 10 highest-ROI actions

1. **R1:** Sleep tabs on memory pressure (and optionally cap awake tabs). Biggest RAM win, little code.
2. **U4 / R5:** Stop sending and storing multi-MB `data:` URLs in downloads, and move the downloads save off the main thread. Low effort; removes a stall every second.
3. **U2:** Run `adoptLegacyEntries` after the background history load, and copy the session backup off-main. Low effort; launch win.
4. **W1 (part 1):** Run the blocker's isolated and cosmetic scripts in `WebEngine.scriptWorld`. One fewer JS global in every frame of every page.
5. **U1:** Make session saves incremental (cache per-tab `interactionState`, skip title-only saves, longer debounce) and stop triggering Spaces sync on title changes.
6. **W2:** A smaller compat shim for content scripts (≈200 KB less parsed per frame per extension).
7. **W3:** Remove duplicate filter rules, use fewer, larger lists, and stop copying every exception into every list. Fewer matching passes on every request, less bytecode.
8. **U5:** Move the loading spinner to a Core Animation layer animation (no main-thread work per frame).
9. **U3:** A precomputed lowercase history index, searched in one pass, for command bar keystrokes.
10. **W1 (part 2):** Per-host main-frame scriptlet bundles generated in Swift. Highest page-speed ceiling, highest effort, so do it after measuring 4.

Smaller cleanups for whenever the code is open anyway: W5 (only re-add rule lists when `blockAds` actually flips), W4 (inject the translation script on demand), R3 (cap `visitDates`), R4 (delete the orphaned 178 MB rule-list folder), U6 (remove the unused `progress`), and B1/B2.

---


## Appendix B: Gemini 4 Neon (`antigravity/gemini-4-neon`)

### TuffBrowser (`desktop/`) Performance, Memory & Bundle-Size Audit

Read-only audit of `desktop` (plus inspection of the existing Release bundle in `build/Build/Products/Release/Tuff.app`, currently **13 MB** total: **11.58 MB** executable, **1.76 MB** `Assets.car`, **149 KB** `public_suffix_list.dat`). All recommendations respect the measured invariants in `AGENTS.md` (opaque window except Glass, no `.shadow` wrapping web views/blurred backdrops, no user-installed fonts in web processes, no WebKit process prewarming/cache, shared `WebEngine.scriptWorld`, generic cosmetic rule list structure, and `domainTrigger`).

---

#### 1. Webpage Speed (High Priority)

##### 1.1 Split `ExtensionCompat.shim` (~230 KB JS) into a tiny content-script shim vs. privileged shim
- **Category:** Webpage Speed (also RAM & Bundle Size)
- **Evidence:** `desktop/TuffBrowser/Extensions/ExtensionCompat.swift:190-200`, `:353-4340` (`ExtensionCompat.patch`, `ExtensionCompat.shim`). The source file is **245 KB** (~230 KB of JS), and `patch()` prepends `shimName` (`__tuff_compat.js`) to **every isolated-world `content_scripts` entry** of every installed extension (`scripts.insert(shimName, at: 0)`). Yet lines 361–364 note that content scripts do not receive the privileged API stand-ins—meaning JavaScriptCore reads, parses, and bytecode-compiles ~4,000 lines of unused background-page polyfills in every extension's content-script world on every matching frame of every webpage.
- **Proposed Fix:** Split `ExtensionCompat.shim` into `__tuff_compat_content.js` (only the ~60–100 lines needed by content scripts: method binding, `i18n.getMessage('')`, `requestIdleCallback`, etc.) for `manifest["content_scripts"]`, and keep `__tuff_compat.js` exclusively for background workers/pages and extension HTML pages. Bump `ExtensionCompat.level` from `"4"` to `"5"` so installed extensions re-patch automatically.
- **Expected Impact:** **High** — drastically reduces per-frame JS parse/compile latency and WebContent JS heap/bytecode overhead whenever any extension with content scripts (1Password, Bitwarden, Dark Reader, etc.) is installed.
- **Effort & Risk:** **Low** effort / **Low** risk — clear boundary already exists inside `shim` (`if (!privileged)`).
- **How to Verify:** Run Speedometer 3.1 + `timeload <url>` via `TUFF_DEBUG_SCRIPT` with 2–3 real extensions installed before/after; inspect WebContent process memory with `footprint`.

##### 1.2 Eliminate `AdvancedContentBlocker`'s 2nd isolated `WKContentWorld`, pre-index scriptlet hostnames, and load cached JS off the main thread
- **Category:** Webpage Speed (also Launch Latency & RAM)
- **Evidence:** `desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:23` (`isolatedWorld = .world(name: "Tuff content blocker")`), `:25-32` (`start(in:)` calls synchronous `Self.read(from:)` via `String(contentsOf:)` on the main thread during the very first `WebEngine.makeConfiguration`), `:78-93` (`rebuildScripts()` injects `main`, `isolated`, and `cosmetic` with `forMainFrameOnly: false` into every frame of every page, including `about:blank`, `tuff://`, and tiny iframes).
  - Creating `"Tuff content blocker"` violates the single-world rule in `AGENTS.md`: every frame on every site allocates a *second* isolated JS global object in addition to `WebEngine.scriptWorld`.
  - Unlike `cosmeticScript` (lines 365–455, which pre-indexes hostnames into a fast `\nhost\t` table and only calls `JSON.parse` when a host matches), `downloadWorld` (`:199-216`) runs uBO Lite's scriptlet bundles directly with `compactingDataLiterals` (`:224-246`). Those bundles execute `JSON.parse(...)` on the massive hostname/arglist arrays on *every frame* just to check if `location.hostname` matches.
- **Proposed Fix:**
  1. Load `main.js`/`isolated.js`/`cosmetic.js` asynchronously on a `.userInitiated` background task in `start(in:)` and attach to `controllers` once ready (matching `ContentBlocker`'s async `lookUp`).
  2. Reuse `WebEngine.scriptWorld` instead of `"Tuff content blocker"` (wrapping `cosmetic`/`isolated` cleanly in an IIFE without leaking globals, or isolating `cssAPI`/`chrome` inside closure locals).
  3. Restrict injection to `http://*/*` and `https://*/*` using `ExtensionContentScripts.makeScript(...)` instead of raw `WKUserScript` + runtime `location.protocol` check (avoids creating the JS global on `about:blank`, `data:`, `tuff://`, and extension frames).
  4. Apply the same `\nhost\t` hostname fast-path index used in `cosmeticScript` (lines 376–416) as a pre-guard around each downloaded ruleset in `downloadWorld` so `JSON.parse(scriptletHostnames)` and `JSON.parse(arglists)` never run on non-matching hosts/frames.
- **Expected Impact:** **High** — eliminates one full JS global per frame across the entire browser, avoids `JSON.parse` of tens of thousands of scriptlet entries on non-matching frames/sites, and removes synchronous multi-hundred-KB disk reads from first-tab creation.
- **Effort & Risk:** **Medium** effort / **Low–Medium** risk (verify no symbol collisions between uBO Lite isolated scriptlets and Tuff's `__tuff*` scripts, and test against uBO scriptlet test pages).
- **How to Verify:** Bare `WKWebView` Speedometer 3.1 benchmark (`AGENTS.md` methodology) comparing `AdvancedContentBlocker` before/after + `timeopen`/`timeload` on multi-iframe news sites.

##### 1.3 Cache `WKUserScript` & handler singletons, make `PageTranslator` on-demand, gate optional scripts, and remove duplicate `applyCookiePolicy`
- **Category:** Webpage Speed (Tab Open & Per-Frame Cost)
- **Evidence:**
  - `desktop/TuffBrowser/Web/WebEngine.swift:222-299`: `makeConfiguration` calls `SiteSettings.applyCookiePolicy(to: [dataStore])` (`:228`), then `makeWebView` calls `applyLiveSettings(to: view)` (`:296`) which immediately calls `SiteSettings.applyCookiePolicy` a *second* time (`:314`) — redundant private-API IPC per tab.
  - Every `makeConfiguration` allocates fresh `WKUserScript` instances instead of reusing `private static let` singletons in: `PictureInPicture.swift:41`, `LiveFavicon.swift:17`, `PopupBlocker.swift:16`, `Passkeys.swift:25`, `PasswordAutofill.swift:43`, `PageTranslation.swift:81`, `WebNotifications.swift:62`, `SiteSettings.swift:932` (`EmbeddedSignIn`), `ExtensionBridge.swift:248`, and `Tab.swift:457`. `WebNotifications.swift:63` and `SiteSettings.swift:936` also instantiate a brand-new `MessageHandler()` per tab.
  - `PageTranslation.swift:80-83` injects a ~80-line script at `.atDocumentStart` on **every page load**, even though translation is only triggered explicitly by the user (or `keepTranslating`).
  - `WebNotifications.swift:60-65` injects a ~150-line script (defining `class Notification`, 18 `Object.defineProperty` calls, wrapping `navigator.permissions.query` and `ServiceWorkerRegistration.prototype`) into **every frame** (`forMainFrameOnly: false`) including Incognito (where `:73` always returns `"denied"`) and cross-origin iframes (where `:128` blocks permission requests).
  - `PopupBlocker.swift:15-18`, `PasswordAutofill.swift:42-45`, and `Tab.swift:456-461` (`contentEditableTrackingSource`, which registers `focusin`/`beforeinput`/`input` capture listeners on every keystroke) install unconditionally even when `blockPopups == false`, `passwords == false`, or `sleepAfterMinutes == 0 && closeIdleAfterHours == 0`.
- **Proposed Fix:**
  1. Cache static `WKUserScript` and `MessageHandler` singletons across all 10 modules; restrict `http://*/*` / `https://*/*` where appropriate via `ExtensionContentScripts.makeScript`.
  2. Remove `PageTranslator`'s startup `WKUserScript` injection; inject `PageTranslator.script` lazily via `evaluateJavaScript` in `detectLanguage` / `translatePage` only when invoked (still registering the lightweight `tuffTranslate` message handler, or registering on demand).
  3. Gate `PopupBlocker`, `PasswordAutofill`, and `UnsavedInputTracking` on their settings (adding/removing on settings change, as `SiteSettings` already does); restrict `WebNotifications` to `http`/`https` (and skip or use a 3-line stub in Incognito).
  4. Remove the duplicate `SiteSettings.applyCookiePolicy` call in `makeConfiguration` (already run in `applyLiveSettings`) or pass a flag.
- **Expected Impact:** **Medium–High** — trims per-tab creation cost and per-frame document-start JS execution on every page/iframe.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** `timeopen <url>` and `timeload <url>` in `TUFF_DEBUG_SCRIPT`, plus Speedometer 3.1 `TodoMVC` / `Editor` subtests.

##### 1.4 Stop `ExtensionCookieAccess` from observing cookies unconditionally and dumping `getAllCookies` on every cookie write
- **Category:** Webpage Speed (Network/IPC Contention & Main-Thread Stalls)
- **Evidence:** `desktop/TuffBrowser/Web/WebEngine.swift:274` calls `ExtensionCookieAccess.shared.watch(dataStore)` on every persistent tab creation. `desktop/TuffBrowser/Extensions/ExtensionCookieAccess.swift:143-178` (`watch`, `cookiesDidChange`, `relaxCookies`) unconditionally calls `store.httpCookieStore.add(self)` even when `domains.isEmpty` (zero extensions with `externally_connectable.matches`). Worse, when *any* single paired extension is installed (e.g. Claude, 1Password), **every cookie change from any website** fires `cookiesDidChange`, which after 0.5s calls `cookieStore.getAllCookies` across **every** profile store in `DataStores.all` — serializing the entire cookie jar over XPC from the Networking process and scanning every cookie on the main thread repeatedly during normal browsing.
- **Proposed Fix:**
  1. Only call `store.httpCookieStore.add(self)` when `!domains.isEmpty` (and call `remove(self)` when `domains` becomes empty).
  2. Track which `WKHTTPCookieStore` triggered `cookiesDidChange(in:)` and only scan *that* store instead of all stores in `DataStores.all`.
  3. Track a set of already-relaxed `(name, domain, path)` keys and debounce more conservatively (e.g., 2–3s, or trigger primarily when a navigation commits to a paired domain / extension side panel opens), and avoid calling `saveRelaxed()` synchronously on the main thread.
- **Expected Impact:** **Medium–High** (High when a paired extension is installed) — eliminates constant XPC cookie-jar dumps during active browsing.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** Instruments Time Profiler + Points of Interest around `relaxCookies` while browsing cookie-heavy sites (e.g., news/YouTube) with a paired extension loaded.

##### 1.5 Move `FaviconStore` image resizing/PNG encoding/disk writes off the main thread, eliminate `getAllCookies` on public favicons, and trim Seamless `refreshHeaderColor` layout thrash
- **Category:** Webpage Speed & UI Speed
- **Evidence:**
  - `desktop/TuffBrowser/Model/Stores.swift:849-872` (`FaviconStore.store`, `remember`) dispatches to `DispatchQueue.main.async` and then calls `image.resized(to: 64)` (uses main-thread AppKit `lockFocus()` in `Utilities.swift:69-78`), `small.pngData` (`Utilities.swift:80-83` — encodes full uncompressed **TIFF** first, re-parses into `NSBitmapImageRep`, then encodes PNG!), and writes PNGs atomically to disk **2–3 times** (`icon:<hash>.png`, `<hostKey>.png`, and `<bareHostKey>.png`) — all synchronously on the main thread right after `didFinish`.
  - `desktop/TuffBrowser/Model/Stores.swift:815-822` (`FaviconStore.request`) calls `cookieStore.getAllCookies` across XPC for *every* uncached favicon download, transferring the entire profile cookie jar just to fetch `/favicon.ico`.
  - `desktop/TuffBrowser/Web/Tab+Web.swift:371,382-383,894-961`: when Seamless mode is active, `refreshHeaderColor` runs `evaluateJavaScript(headerColorScript)` (3× `document.elementFromPoint` + `getComputedStyle`, forcing synchronous style/layout!) **three times** per page load (`0s`, `+0.8s`, `+2.5s`), plus on `themeColor` KVO and SPA URL changes (`+0.4s`).
- **Proposed Fix:**
  1. Replace `NSImage.resized` + `pngData` with `CGContext` + `CGImageDestination` (zero TIFF round-trip, thread-safe), run decode/resize/PNG-encode/atomic writes on a background utility queue, and only hop to main to update `memory`/`fetched` and call `completion`. Also avoid writing duplicate identical PNG bytes when `hostKey` points to the same file (or symlink / map in `pages.json`).
  2. In `FaviconStore.request`, try fetching without cookies first (or use a `WKWebsiteDataStore`/cached domain-filtered cookie check only on 401/403 or known auth hosts) instead of dumping `getAllCookies` for every site's favicon.
  3. For Seamless `refreshHeaderColor`: coalesce/cancel pending delayed checks when `themeColor` or an earlier check already succeeded, skip the `+2.5s` retry if `+0.8s` matched `0s`, and run `headerColorScript` in `WebEngine.scriptWorld` (only for the currently visible tab — `BrowserState.isOnScreen(self)` — rather than background tabs!).
- **Expected Impact:** **Medium** — removes main-thread hitches right as pages finish loading and cuts redundant forced layouts in WebContent under Seamless mode.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** `hitch start` / `timeload <url>` / `hitch stop` in `TUFF_DEBUG_SCRIPT`, and Instruments Time Profiler on `FaviconStore.store` & `FaviconStore.request`.

---

#### 2. UI Speed & Responsiveness (High Priority)

##### 2.1 Fix launch-blocking synchronous `HistoryStore` decode in `BrowserState.restore()`, plus move startup disk I/O off the main thread
- **Category:** UI Speed (Launch Latency)
- **Evidence:**
  - `HistoryStore` (`desktop/TuffBrowser/Model/Stores.swift:47-79`) was explicitly designed to read `history.json` on a background queue so a large history (up to 20,000 entries) doesn't block launch. `AppDelegate.applicationDidFinishLaunching` (`AppDelegate.swift:341-342`) even comments: *"Starts reading history from disk in the background, before the first page wants it."*
  - **Bug:** Earlier, in `applicationWillFinishLaunching` (`AppDelegate.swift:333`), `mainState.restore()` calls `HistoryStore.shared.adoptLegacyEntries(profileID: profiles[0].id)` (`desktop/TuffBrowser/Model/BrowserState.swift:1839`). `adoptLegacyEntries` (`Stores.swift:115-116`) immediately calls `ensureLoaded()`, which **synchronously reads and JSON-decodes the entire `history.json` on the main thread before the main window is even created!**
  - In the same `restore()` path (`BrowserState.swift:1740-1742`), `readSession()` synchronously decodes `session.json` and synchronously copies it to `session.backup.json` via `FileManager.copyItem` on the main thread, and `Tab.init` (`Tab.swift:186`) synchronously calls `FaviconStore.shared.cachedIcon(for: url)` (which synchronously decodes `pages.json` and loads PNGs from disk for every restored tab across every space!).
  - Also during `applicationWillFinishLaunching`, `ExtensionManager.start()` (`AppDelegate.swift:332` -> `ExtensionManager.swift:348-371,393-397`) runs `ExtensionCompat.refresh(extensionAt:)` (reads/compares ~230 KB shim + multiple files per extension), `ExtensionDNR.applyDisabledRules(...)`, and an unconditional `update(record.id)` -> `saveRecords()` (writing `extensions.json` once per extension even if nothing changed) **synchronously on `@MainActor`**.
- **Proposed Fix:**
  1. Make `HistoryStore.adoptLegacyEntries(profileID:)` set a `pendingLegacyProfileID` that runs inside `absorb(_:)` once the background read completes (or persist a one-time `UserDefaults` migration flag once legacy entries are gone).
  2. Move the `session.backup.json` copy onto `BrowserState.sessionWriter`, and load restored tabs' favicons asynchronously off the main thread (only hydrating visible/current-space favicons first).
  3. Move `ExtensionCompat.refresh` and `ExtensionDNR.applyDisabledRules` onto a background `Task.detached(priority: .userInitiated)` before constructing `WKWebExtension`, and guard `ExtensionManager.load`'s `update(record.id)` so `saveRecords()` only writes if `name`, `version`, or `lastError` actually changed.
- **Expected Impact:** **High** — removes hundreds of milliseconds to >1s of cold-launch main-thread stalls for users with large histories, many tabs, or several extensions.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** Measure launch-to-first-frame and launch-to-first-commit with Instruments App Launch template on a realistic profile (15k history entries, 50 tabs, 5 extensions).

##### 2.2 Isolate `pagerPosition` & `currentTint` from `RootView` / `.environment(\.accent)` and tighten `BrowserWindowController.observeModel()`
- **Category:** UI Speed & Responsiveness (120Hz Space Swipe & Tab Switch)
- **Evidence:**
  - `desktop/TuffBrowser/Window/RootView.swift:27,114`: `RootView.body` directly reads `state.currentTint` twice (`WindowBackground(tint: Color(nsColor: state.currentTint), ...)` and `.environment(\.accent, Color(nsColor: state.currentTint.derivedAccent))`). `BrowserState.currentTint` (`BrowserState.swift:264-278`) reads `state.pagerPosition` (updated on **every trackpad scroll event** during two-finger space swipe) and `state.selectedTab?.headerColor`. Changing `.environment(\.accent, ...)` at the top of `RootView` invalidates `RootView`, `WindowBackground`, `PageArea`, `SidebarView`, and every descendant reading `@Environment(\.accent)` (including every `TabDropTarget`, `FavoriteTile`, `URLPill`, `DownloadsButton`) on every single swipe frame!
  - `desktop/TuffBrowser/Window/BrowserWindowController.swift:151-168`: `observeModel()` unconditionally tracks `_ = state.selectedTab?.headerColor` (line 155), which walks `currentSpace`, `selectedTabID`, `favorites`, `allPinned`, and `tabs`. Consequently, **every tab switch, open, or close**—even when Seamless style is off—re-runs `applyTheme()`, `layoutTrafficLights()`, and `applyWebAppearance()` (which iterates `state.allTabs`).
- **Proposed Fix:**
  1. Push `state.currentTint` reading *inside* `WindowBackground` (so only the background layer re-renders on `pagerPosition` ticks) instead of passing `tint:` from `RootView.body`.
  2. Derive `.environment(\.accent, ...)` from the **settled** space tint (`currentSpace.color`, or `selectedTab?.headerColor` only when Seamless) rather than live fractional `pagerPosition`, so swiping spaces never churns the environment across the entire view hierarchy.
  3. In `BrowserWindowController.observeModel()`, only read `state.selectedTab?.headerColor` when `state.theme.style == .seamless`, and separate traffic-light layout observation (`tabLayout`, `sidebarVisible`, `sidebarPeeking`, `isFullscreen`) from theme observation.
- **Expected Impact:** **High** — directly targets the main cause of dropped frames during space swipes and tab switching.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** Run `hitch start; swipeanim 1 0.5; hitch stop swipe` in `TUFF_DEBUG_SCRIPT` (`PerfProbe.swift:11,16-38`) and compare hitch rate/p99 frame time before and after.

##### 2.3 Eliminate per-tab-row SwiftUI invalidation, offscreen compositing passes (`MASK`/`SHADOW`/`BLEND`), and unthrottled download-progress updates
- **Category:** UI Speed & Responsiveness
- **Evidence:**
  - **Eager lists + heavy per-row modifiers:** `SpacePage` (`desktop/TuffBrowser/Sidebar/SidebarView.swift:575`) uses an eager `VStack` (not `LazyVStack`) inside `ScrollView`, rendered simultaneously for up to 3 spaces (`SpacePager`, line 523). `RegularStripTabs` (`TabStrip.swift:94`) likewise uses an eager `HStack`.
  - **Per-row `isLoading` fan-out:** `TabRow` (`SidebarView.swift:1420`), `FavoriteTile` (`SidebarView.swift:444`), `StripTab` (`TabStrip.swift:250`), and `CompactStripTab` (`TabStrip.swift:291`) all call `.accessibilityLabel(Text(tab.accessibilityDescription))` in `body`. `Tab.accessibilityDescription` (`Tab.swift:685-692`) reads `tab.isLoading`, `tab.isAwake`, `tab.isPlayingAudio`, etc. — defeating the `TabIcon` isolation and re-rendering the entire row whenever `isLoading` toggles.
  - **Repeated URL parsing on render:** `TabRow` (`SidebarView.swift:1253`) and `CompactStripTab` (`TabStrip.swift:280`) call `tab.isAwayFromHome` -> `Tab.samePage` (`Tab.swift:217-237`), which allocates and parses **two `URLComponents`** on every render of every pinned/favourite tab.
  - **Offscreen render-server passes (flagged by `PerfProbe.layerTree`):**
    - `.mask(LinearGradient(...))` on every `TabRow` (`SidebarView.swift:1322-1327`), `SplitTabHalf` (`:737-742`), and `StripTab` (`TabStrip.swift:187-192`) — forces an offscreen mask pass per visible tab row.
    - `.shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 3, y: 1)` on every `TabRow` (`SidebarView.swift:1396`), `SplitTabHalf` (`:775`), and `StripTile` (`TabStrip.swift:148`) — creates pathless shadow layer properties even for unselected rows (`opacity: 0`).
    - `TabDropTarget` (`SidebarView.swift:1679-1716`) attaches an `.overlay` + `.onGeometryChange(for: CGSize.self)` + `state.splitDropTargetID` observation + `@Environment(\.accent)` to **every row** even when `state.draggingTab == nil`.
    - `WindowBackground` (`RootView.swift:399-405`) applies `.blendMode(.overlay)` to the full-window tiled `Grain.image` behind the entire window.
  - **Unthrottled download progress UI churn:** `DownloadManager.attach` (`Stores.swift:1104-1115`) observes `download.progress.completedUnitCount` and dispatches `item.fraction = value` on **every incoming network chunk** (hundreds of times/sec on fast connections) with zero throttling. `DownloadsButton` (`SidebarView.swift:1837-1851`) is always visible on screen and animates `fraction` via `.animation(.easeOut(duration: 0.3), value: fraction)`.
- **Proposed Fix:**
  1. Switch `SpacePage`'s tab list to `LazyVStack(spacing: 2)` (and `LazyHStack` when `RegularStripTabs` overflows).
  2. Move `accessibilityLabel` updates or drop `isLoading` from the row's direct observation (or cache `isAwayFromHome` as a stored Bool updated only when `url`, `homeURL`, or `homeLandingURL` changes).
  3. Only apply `.shadow(...)` (or `OutlineShadow`) when `selected == true` (conditional modifier, not `opacity: 0`), replace `.mask(LinearGradient(...))` with standard `.truncationMode(.tail)` or apply a single trailing gradient overlay only when text overflows, and short-circuit `TabDropTarget`'s overlay/geometry tracking when `state.draggingTab == nil`.
  4. Throttle `DownloadManager.attach`'s KVO updates to `item.fraction` / `item.bytesReceived` to ~10–15 Hz (e.g., ≥66 ms interval or ≥0.5% delta, always flushing on completion).
- **Expected Impact:** **High** — noticeably smoother scrolling/hovering with 30–100+ tabs, fewer Core Animation offscreen passes, and zero UI hitching during high-speed downloads.
- **Effort & Risk:** **Medium** effort / **Low** risk (`LazyVStack` drag-and-drop transitions should be spot-checked).
- **How to Verify:** Run `layers /tmp/layers.txt` via `TUFF_DEBUG_SCRIPT` (`PerfProbe.swift:77`) to verify `masks`/`pathless` shadow counts drop dramatically; run `hitch start` while scrolling a 80-tab sidebar and during a 100 MB/s local download.

##### 2.4 Index `HistoryStore` for Command Bar keystrokes and make `FaviconStore` lookups non-blocking
- **Category:** UI Speed (Command Bar Typing Latency)
- **Evidence:**
  - On **every single keystroke** in `CommandBarView.refresh` (`desktop/TuffBrowser/CommandBar/CommandBar.swift:425-520`):
    - Calls `HistoryStore.shared.hostCompletion(for: input, ...)` (`Stores.swift:308-319`): linearly scans all up to 20,000 `HistoryEntry` items, computing `e.url.displayHost.lowercased()` on each.
    - Calls `HistoryStore.shared.search(query, ...)` (`Stores.swift:321-344`): linearly scans all 20,000 entries *again*, computing `e.url.displayHost.lowercased()`, `e.url.absoluteString.lowercased()`, and `e.title.lowercased()` (60,000+ temporary `String` allocations on the main thread per keystroke!) and then sorts all matches instead of maintaining a top-K heap.
  - On **every `⌘T`** (`zeroStateSuggestions`, `CommandBar.swift:412`), `HistoryStore.topSites(limit: 8, ...)` (`Stores.swift:410-415`) copies and sorts **all 20,000** entries by visit count on the main thread.
  - Both `CommandBarView` (`CommandBar.swift:418,453,464,508,517`) and `BookmarksBar` (`BookmarksBar.swift:219`) call `FaviconStore.shared.cachedIcon(for:)` synchronously on the main thread — which calls `loadPages()` (synchronous JSON decode of up to 4,000 entries) and `NSImage(contentsOf:)` (synchronous disk read + PNG decode in `Stores.swift:648-655`)!
- **Proposed Fix:**
  1. Precompute and cache lowercased `searchHost`, `searchTitle`, `searchURL` on `HistoryEntry` (in memory, non-Codable), plus a small per-profile `hostVisitTotals: [String: Int]` dictionary updated incrementally on `record`/`delete`/`absorb` so `hostCompletion` scans unique hosts (hundreds, not 20k URLs) and `topSites` is cached/invalidated on mutation.
  2. Maintain top-`limit` insertion in `HistoryStore.search` (avoiding sorting thousands of matches for `limit = 3`), or run `search` asynchronously on a dedicated serial queue with cancellation on the next keystroke.
  3. Split `FaviconStore` into `memoryCachedIcon(for:)` (pure `NSCache` lookup, safe on main thread) and `cachedIconAsync(for:completion:)` (reads `pages.json` and disk PNGs on a background queue, updating SwiftUI rows smoothly when ready).
- **Expected Impact:** **High** — makes `⌘T`/`⌘L` opening and fast typing instant even with 20,000 imported history entries.
- **Effort & Risk:** **Medium** effort / **Low** risk.
- **How to Verify:** Seed 20,000 history entries and profile typing 10 characters in `CommandBarView` with Instruments Time Profiler (measure ms per `refresh(for:)` call).

##### 2.5 Stop `BrowserState.saveNow()` from calling `WKWebView.interactionState` on the main thread for every awake tab every 1 second (and twice per pinned tab!)
- **Category:** UI Speed & RAM / Disk I/O
- **Evidence:** `desktop/TuffBrowser/Model/BrowserState.swift:1648-1723`. Every tab switch, title update, URL commit, or `didFinish` schedules `saveNow()` after 1 second (`Debouncer(delay: 1)`). Inside `saveNow()` (on the main thread):
  - `snap(_ t: Tab)` reads `t.sessionState`, which synchronously calls `webView.interactionState as? Data` (`Tab.swift:207`) for **every awake tab across all spaces** — serializing WebKit's full back/forward history binary plist synchronously on the main thread.
  - **Double serialization bug:** Lines 1671–1677 call `snap` **twice** for every pinned tab: once for legacy `pinned: s.allPinned.map(snap)` and again for `pinnedItems: ...`! Every pinned tab's `interactionState` is both serialized twice on the main thread and written twice (as Base64!) into `session.json`.
- **Proposed Fix:**
  1. Eliminate duplicate `history` in the legacy `pinned` array (write `history: nil` in `pinned` since `pinnedItems` carries it, or stop writing `pinned` once migrated).
  2. Cache each tab's `sessionState` and mark it dirty only when navigation actually commits (`didCommit` / `didSameDocumentNavigation` / `sleep()`), rather than calling `webView.interactionState` on every awake tab just because the user switched tabs or a single tab's title changed.
  3. Store per-tab `interactionState` blobs as separate binary files under `SessionHistory/<tabID>.bin` (written only for dirty tabs!) instead of Base64-encoding megabytes of unchanged blobs into `session.json` on every 1-second debounced save.
- **Expected Impact:** **High** — removes recurring main-thread hitches during browsing, cuts `session.json` size/write amplification by 5–20×, and speeds up `restore()` decoding.
- **Effort & Risk:** **Medium** effort / **Low–Medium** risk (keep backward-compatible decode of inline `history` in `TabSnapshot` and ensure `BackupItem.paths` includes any new folder per `AGENTS.md`!).
- **How to Verify:** Instruments Time Profiler + File Activity trace while browsing with 25 awake/pinned tabs; compare `session.json` size and `saveNow()` main-thread duration before/after.

---

#### 3. RAM Usage (High Priority)

##### 3.1 Add macOS memory-pressure tab sleeping, an awake-tab ceiling, and a sleep timer for Incognito windows
- **Category:** RAM Usage
- **Evidence:**
  - `desktop/TuffBrowser/Model/BrowserState.swift:1543-1564`: `sleepIdleTabs()` only runs on a 60-second timer using a fixed `sleepAfterMinutes = 30` (`AppSettings.swift:380`). A user opening 40 heavy tabs in 15 minutes accumulates 40 live `WKWebView`s + WebContent processes (~4–8 GB RAM) with zero automatic reclamation until 30 minutes elapse.
  - `desktop/TuffBrowser/Model/BrowserState.swift:157-163`: `BrowserState.init(incognito:)` **never calls `startSleepTimer()`**, so Incognito tabs never sleep at all!
- **Proposed Fix:**
  1. Register a `DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)` in `BrowserState`: on `.warning`, sleep the least-recently-active background non-busy tabs (starting with tabs idle > 5 min); on `.critical`, sleep all non-onscreen non-busy tabs immediately.
  2. Optionally add a soft awake-tab cap (e.g., LRU sleep background tabs beyond ~15–20 awake tabs if idle > 2 min).
  3. Call `startSleepTimer()` in `init(incognito:)` and invalidate `sleepTimer` in `tearDownAll()`.
- **Expected Impact:** **High** — directly caps worst-case multi-GB WebContent RAM growth under heavy tab usage and fixes unbounded Incognito memory retention.
- **Effort & Risk:** **Low** effort / **Low** risk (`Tab.isBusy` and `checkUnsavedInput` already protect active media/forms).
- **How to Verify:** Simulate pressure with `sudo memory_pressure -l warn` or open 30 tabs (including Incognito) and measure aggregate `Tuff` + `com.apple.WebKit.WebContent` footprint via `footprint` / Activity Monitor.

##### 3.2 Bound `HistoryEntry.visitDates` and offload `ClosedTab` / sleeping-tab `sessionState` blobs from RAM
- **Category:** RAM Usage (also Disk & JSON Encode/Decode Speed)
- **Evidence:**
  - `desktop/TuffBrowser/Model/Stores.swift:13,144`: `HistoryEntry.visitDates: [Date]` appends `now` on every visit and is **never bounded**. Heavy daily sites (GitHub, Gmail, Slack, YouTube) accumulate thousands of `Date` timestamps per URL across up to 20,000 entries, bloating both in-memory `HistoryStore.entries` and `history.json`.
  - `desktop/TuffBrowser/Model/BrowserState.swift:98-99,436-441` & `Tab.swift:79,83`: `closedTabs` keeps up to 30 `ClosedTab` structs in RAM, each holding its full `sessionState: Data?` binary plist blob, and every sleeping `Tab` holds `savedInteractionState` in RAM indefinitely.
- **Proposed Fix:**
  1. Cap `HistoryEntry.visitDates` to the most recent N visits (e.g., 50 or 100, while keeping the accurate `visits: Int` counter).
  2. Pair with Action 2.5: store `sessionState` blobs on disk (`SessionHistory/<id>.bin`) rather than pinning them in RAM for all sleeping and recently closed tabs, loading lazily only on `wake()` or `reopenClosedTab()`.
- **Expected Impact:** **Medium** — prevents monotonic RAM growth in long-lived profiles with heavy history and dozens of sleeping/closed tabs.
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** Compare `footprint` and `history.json`/`session.json` sizes on a profile with 10k+ history entries and 50 sleeping + 30 closed tabs.

##### 3.3 Suspend/tear down idle `ExtensionEventPush` `EventRelay` `WKWebView`s and prune retained `WKFrameInfo`/cache dictionaries
- **Category:** RAM Usage
- **Evidence:**
  - `desktop/TuffBrowser/Extensions/ExtensionEventPush.swift:18,41-44,168-244`: Every extension that subscribes to *any* native-API event permanently allocates an `EventRelay` owning a live hidden `WKWebView` (`__tuff_events.html`) backed by an extension WebContent process. It is never torn down while the extension stays loaded—even if the event rarely or never fires again—holding tens of MB of WebKit process overhead per extension.
  - `desktop/TuffBrowser/Web/WebNotifications.swift:36-44,162`: `routes: [String: Route]` stores `let frame: WKFrameInfo` strongly for every notification shown. If a notification expires or is cleared while Tuff isn't handling it—or the tab closes—entries are never pruned on `tearDownWebView()`.
  - `desktop/TuffBrowser/Extensions/ExtensionMenus.swift:52`: `captures: [ObjectIdentifier: CapturedTarget]` adds an entry per webView on right-click and never removes it on `tearDownWebView()`.
  - `desktop/TuffBrowser/Model/Stores.swift:517,520,532` & `Support/FaviconColors.swift:12`: `FaviconStore.memory` sets `countLimit = 400` without `totalCostLimit`; `FaviconStore.fetched: [String: Date]` grows unboundedly over a session; `FaviconColors.cache` has neither `countLimit` nor `totalCostLimit`.
- **Proposed Fix:**
  1. Add an inactivity timeout (e.g., 60–120s with empty `pending`) to `EventRelay` that tears down its hidden `WKWebView` and recreates it lazily on the next `send(...)`.
  2. Call `WebNotifications.shared.webViewDidTearDown(view)` and `ExtensionMenus.shared.webViewDidTearDown(view)` from `Tab.tearDownWebView()`, plus cap/TTL `WebNotifications.routes` (e.g., prune entries whose `webView == nil` or older than 24h).
  3. Set `totalCostLimit` on `FaviconStore.memory` (~16 MB) and `countLimit = 100` on `FaviconColors.cache`; prune stale entries from `FaviconStore.fetched`.
- **Expected Impact:** **Medium** — reclaims 20–60+ MB of idle WebContent memory per subscribed extension and closes small long-session leaks.
- **Effort & Risk:** **Low** effort / **Low** risk (note: verify `EventRelay` lazy wake latency is acceptable for frequent events like `webNavigation`; only idle-tear down relays with no recent traffic).
- **How to Verify:** `vmmap` / `footprint` / `leaks` on `Tuff` and its `WebContent` helper processes after installing 3–5 extensions and opening/closing 50 tabs.

---

#### 4. App Bundle Size (Low Priority)

##### 4.1 Optimize Release compiler/linker/strip settings in `desktop/project.yml`
- **Category:** App Bundle Size
- **Evidence:** `desktop/project.yml:100-110` currently builds Release with `SWIFT_OPTIMIZATION_LEVEL: -O`, `STRIP_STYLE: non-global`, no LTO, and full Swift reflection metadata. Inspecting `build/Build/Products/Release/Tuff.app/Contents/MacOS/Tuff` (**11.58 MB**) directly shows:
  - `__TEXT.__text`: **8.71 MB** (inflated by `-O` aggressive inlining/specialization of SwiftUI views)
  - Swift reflection sections (`__swift5_typeref` 487 KB + `__swift5_fieldmd` 62 KB + `__swift5_capture` 52 KB + `__swift5_reflstr` 33 KB + `__swift5_assocty` 11 KB): **~645 KB**
  - `__LINKEDIT`: **274 KB** with **30,334 unstripped global symbols** (`nm` shows 30,972 total symbols vs. only 638 undefined) because `STRIP_STYLE: non-global` leaves global symbols intact.
- **Proposed Fix:** In `project.yml` under `TuffBrowser` → `configs` → `Release`:
  - Switch `SWIFT_OPTIMIZATION_LEVEL: -Osize` (keep `-O` only if a hot module like `Downloads/Engine` needs it—though BitTorrent/UI are I/O-bound and SwiftUI views shrink dramatically under `-Osize`).
  - Enable `LLVM_LTO: YES_THIN`.
  - Set `STRIP_STYLE: all`, `STRIP_SWIFT_SYMBOLS: YES`, and `DEAD_CODE_STRIPPING: YES`.
  - Test `SWIFT_REFLECTION_METADATA_LEVEL: without-names` (or `none` if `Mirror` / `Codable` reflection isn't relying on runtime type names; verify `TuffBrowserTests` passes!).
- **Expected Impact:** **High for bundle size** — typically cuts a Swift/SwiftUI executable by **25–40% (~3–4.5 MB saved)** with faster cold paging from disk (`__TEXT` working set shrinks).
- **Effort & Risk:** **Low** effort / **Low–Medium** risk (verify `Codable`, `TuffBrowserTests`, and Release crash-symbolication dSYM workflow; `STRIP_STYLE: all` still produces full dSYMs if `DEBUG_INFORMATION_FORMAT: dwarf-with-dsym` is set).
- **How to Verify:** `make release && make size`, `size -m`, and `make test`; check cold-start paging and Speedometer/Torrent throughput to confirm no regressions from `-Osize`.

##### 4.2 Convert `AppIcon.icon` artwork from 641 KB raster PNG to vector SVG (cuts `Assets.car` from 1.76 MB to ~200 KB)
- **Category:** App Bundle Size
- **Evidence:** `desktop/TuffBrowser/Resources/AppIcon.icon/Assets/Artwork.png` is a **641 KB** 1024×1024 raster PNG. `xcrun assetutil --info build/Build/Products/Release/Tuff.app/Contents/Resources/Assets.car` shows `Assets.car` is **1.76 MB**, of which **1.66 MB (94%)** is `AppIcon` stored **3 times at 1024×1024** (`AppIcon512x512@2x` 513 KB + `AppIcon1024x1024` 513 KB + `AppIcon_Assets/Artwork` 448 KB + `512x512` 141 KB). Meanwhile, `branding/TuffBrowser Logo.svg` already exists in the repo.
- **Proposed Fix:** Use a clean vector SVG layer in `AppIcon.icon` (updating `desktop/scripts/make-icon.swift`) or pre-quantize/lossless-optimize `Artwork.png` and ensure `AppIcon.icon` doesn't duplicate both `512x512@2x` and `1024x1024@1x` unnecessarily.
- **Expected Impact:** **Medium** (~1.0–1.5 MB off the 13 MB app bundle / ~10% total bundle reduction).
- **Effort & Risk:** **Low** effort / **Low** risk (visually verify icon in Dock, Finder, About, and DMG).
- **How to Verify:** `make icon && make release && make size` + `assetutil --info`.

##### 4.3 Minify embedded JS/HTML literals & compress `public_suffix_list.dat`
- **Category:** App Bundle Size (minor launch/memory win)
- **Evidence:**
  - `desktop/TuffBrowser/Extensions/ExtensionCompat.swift` embeds **~230 KB** of heavily commented, formatted JS directly into `__TEXT.__const` (627 KB total in the Release binary, along with `DownloadsPageTemplate.swift` and `InternalPages.swift`).
  - `desktop/TuffBrowser/Resources/public_suffix_list.dat` is **149 KB** uncompressed plain text (also loaded/parsed into `Set<String>` in `PublicSuffix.swift:19-45`).
- **Proposed Fix:** Strip comments/redundant whitespace from `ExtensionCompat.shim` (or ship as a minified bundled `.js` resource read once rather than compiled into `__TEXT.__const`), and store `public_suffix_list.dat` LZFSE-compressed (`Data.decompressed(using: .lzfse)` via Compression framework in `PublicSuffix.swift` — shrinks 149 KB → ~45 KB).
- **Expected Impact:** **Low** (~200–250 KB bundle reduction; also reduces `ExtensionCompat.shim` parse time on extensions).
- **Effort & Risk:** **Low** effort / **Low** risk.
- **How to Verify:** `make release && make size` + `PasswordStoreTests` (which exercises `PublicSuffix`).

---

#### Top 10 Highest-ROI Actions (Ranked)

1. **Fix synchronous `HistoryStore` load in `BrowserState.restore()` & offload `ExtensionCompat.refresh` / backup copy** *(UI Speed / Launch — High Impact, Low Effort)* — `BrowserState.swift:1839`, `Stores.swift:115`, `ExtensionManager.swift:365`.
2. **Split `ExtensionCompat.shim` (~230 KB) into tiny content-script shim vs. privileged shim** *(Webpage Speed & RAM — High Impact, Low Effort)* — `ExtensionCompat.swift:190-200,353-4340`.
3. **Move `state.currentTint`/`pagerPosition` out of `RootView` & `.environment(\.accent)`, and scope `BrowserWindowController.observeModel()`** *(UI Speed / 120Hz Swipes — High Impact, Low Effort)* — `RootView.swift:27,114`, `BrowserWindowController.swift:151-168`.
4. **Stop `BrowserState.saveNow()` from calling `WKWebView.interactionState` on every awake tab every 1s (and twice per pinned tab)** *(UI Speed & RAM/Disk — High Impact, Medium Effort)* — `BrowserState.swift:1656-1693`.
5. **Eliminate `AdvancedContentBlocker`'s 2nd `WKContentWorld`, pre-index scriptlet hostnames, restrict to `http`/`https`, and load cached JS off main thread** *(Webpage Speed & RAM — High Impact, Medium Effort)* — `AdvancedContentBlocker.swift:23-32,78-93,199-246`.
6. **Add memory-pressure tab sleeping, awake-tab cap, and Incognito sleep timer** *(RAM Usage — High Impact, Low Effort)* — `BrowserState.swift:157-163,1543-1564`.
7. **Index `HistoryStore` (precomputed search fields + host table) and make `FaviconStore` cache reads async** *(UI Speed / Command Bar — High Impact, Medium Effort)* — `Stores.swift:308-344,410-415,596-655`, `CommandBar.swift:412-520`.
8. **Optimize sidebar/tab-strip rows (`LazyVStack`, remove `isLoading` from `accessibilityDescription` observation, cut per-row `.mask`/`.shadow`/idle `TabDropTarget`, throttle download KVO)** *(UI Speed — High Impact, Medium Effort)* — `SidebarView.swift:575,1253,1322-1424,1679-1716,1837-1851`, `TabStrip.swift:94,148,187-192`, `Stores.swift:1104-1115`.
9. **Cache `WKUserScript`/handler singletons, make `PageTranslator` on-demand, gate optional scripts, and stop unconditional `ExtensionCookieAccess` `getAllCookies` XPC dumps** *(Webpage Speed — Medium–High Impact, Low Effort)* — `WebEngine.swift:222-314`, `PageTranslation.swift:80-83`, `ExtensionCookieAccess.swift:143-178`.
10. **Move `FaviconStore` resize/PNG/disk writes off main thread (skipping TIFF round-trip & `getAllCookies`) + optimize Release `-Osize`/Thin LTO/`STRIP_STYLE: all` & `AppIcon.icon` SVG** *(Webpage Speed + ~4–5.5 MB Bundle Size — Medium Impact, Low Effort)* — `Stores.swift:815-872`, `Utilities.swift:69-83`, `project.yml:100-110`, `AppIcon.icon`.

---


## Appendix C: K3.1 Pro (`acpRegistry_kimi_code/kimi-code/k3.1-pro`)

### TuffBrowser performance audit

Read-only audit of the current working tree is complete. No files were modified and no builds were run. Findings below come from code inspection; impact ratings are expected, not measured results. The only measurement taken was `make size` against the existing Release artifact.

#### Existing strengths to preserve

- `WindowSurface.apply` already makes non-Glass windows opaque, and `WebCard` uses a path-based `CardShadow`: [BrowserWindowController.swift:433](desktop/TuffBrowser/Window/BrowserWindowController.swift:433), [RootView.swift:594](desktop/TuffBrowser/Window/RootView.swift:594).
- User-installed fonts remain disabled, and there is no process prewarming or web-process cache: [WebEngine.swift:193](desktop/TuffBrowser/Web/WebEngine.swift:193), [WebEngine.swift:246](desktop/TuffBrowser/Web/WebEngine.swift:246).
- Generic and site-bound blocker rules retain the measured optimizations: [FilterListParser.swift:503](desktop/TuffBrowser/Web/FilterListParser.swift:503), [FilterListParser.swift:550](desktop/TuffBrowser/Web/FilterListParser.swift:550).
- Restored tabs are lazy; only the selected tab and split partner wake initially. Background tabs already sleep after a configurable interval: [BrowserState.swift:1842](desktop/TuffBrowser/Model/BrowserState.swift:1842), [BrowserState.swift:1541](desktop/TuffBrowser/Model/BrowserState.swift:1541), [Tab.swift:392](desktop/TuffBrowser/Model/Tab.swift:392).

#### Detailed findings

##### 1. Session restoration defeats background history loading

- **Category:** UI Speed / launch latency.
- **Evidence:** `HistoryStore.init` starts a background read at [Stores.swift:72](desktop/TuffBrowser/Model/Stores.swift:72), but `ensureLoaded()` synchronously reads and decodes the same JSON on the calling thread at [Stores.swift:90](desktop/TuffBrowser/Model/Stores.swift:90). `BrowserState.restore()` immediately calls `HistoryStore.shared.adoptLegacyEntries` at [BrowserState.swift:1839](desktop/TuffBrowser/Model/BrowserState.swift:1839); that method calls `ensureLoaded()` at [Stores.swift:115](desktop/TuffBrowser/Model/Stores.swift:115). Restoration runs inside `applicationWillFinishLaunching` at [AppDelegate.swift:320](desktop/TuffBrowser/App/AppDelegate.swift:320). This can produce both a background and foreground read/decode of a large history file.
- **Proposed Fix:** Give history loading a completion path and run legacy-profile adoption after the initial background `absorb`. Coordinate early `record` calls through the existing merge path rather than letting `ensureLoaded()` perform a second read. Avoid a simple `asyncAfter`, which would retain the race.
- **Expected Impact:** **High** with a large/imported history; negligible once history is small. It removes duplicate disk I/O, JSON decoding, and main-thread index construction from launch.
- **Effort & Risk:** **Low–Medium**. The change is localized, but early visits and the one-time profile migration must remain ordered correctly.
- **How to Verify:** Use a large synthetic `history.json`; instrument launch with Instruments File I/O and Time Profiler. Confirm exactly one read/decode, no `ensureLoaded()` on the main thread during launch, and identical migrated history. Use `hitch start` around cold launch.

##### 2. Favicon lookup and encoding perform synchronous main-thread disk/image work

- **Category:** Webpage Speed / UI Speed.
- **Evidence:** Every `Tab.init` can call `FaviconStore.cachedIcon` at [Tab.swift:178](desktop/TuffBrowser/Model/Tab.swift:178}. That reaches synchronous `pages.json` decoding in `loadPages()` and `NSImage(contentsOf:)` in `image(forKey:)` at [Stores.swift:596](desktop/TuffBrowser/Model/Stores.swift:596), [Stores.swift:612](desktop/TuffBrowser/Model/Stores.swift:612), and [Stores.swift:648](desktop/TuffBrowser/Model/Stores.swift:648). On a new icon, `FaviconStore.store` hops to the main queue, resizes, PNG-encodes, and writes at [Stores.swift:849](desktop/TuffBrowser/Model/Stores.swift:849). `remember` can PNG-encode the same image again for each host alias at [Stores.swift:866](desktop/TuffBrowser/Model/Stores.swift:866). Navigation invokes this pipeline from `didFinish` at [Tab+Web.swift:384](desktop/TuffBrowser/Web/Tab+Web.swift:384).
- **Proposed Fix:** Split metadata lookup, image loading, and persistence:
  1. Preload/decode `pages.json` off-main.
  2. Add asynchronous icon lookup with per-key request coalescing; update the tab when ready instead of doing disk reads in `Tab.init`, navigation callbacks, or command-bar rendering.
  3. Resize and encode using bitmap/CGImage work off-main, produce PNG data once, then write the icon and host aliases from that same `Data` on a serial utility queue.
- **Expected Impact:** **High** for cold icon caches and sessions with many restored tabs; **Medium** for ordinary navigation cache misses. It also removes repeated PNG encoding.
- **Effort & Risk:** **Medium**. Preserve per-profile behavior, late-result cancellation via `faviconRequest`, and main-thread-only SwiftUI updates.
- **How to Verify:** Add an injected favicon-cache directory for benchmarking. Compare cold/warm `timeopen` and `timeload`, and record `hitch` statistics during restoration and navigation to previously unseen sites. Instruments should show no favicon file reads or PNG encoding on the main thread.

##### 3. Every privacy change reconfigures every live web view and reinstalls blocker lists

- **Category:** UI Speed / Webpage Speed.
- **Evidence:** `AppSettings.privacy.didSet` calls `webSettingsChanged()` for any privacy-field difference at [AppSettings.swift:411](desktop/TuffBrowser/Model/AppSettings.swift:411). That iterates all awake tabs, invokes `WebEngine.applyLiveSettings`, then calls `ContentBlocker.settingsChanged()` at [AppSettings.swift:513](desktop/TuffBrowser/Model/AppSettings.swift:513). With blocking enabled, `ContentBlocker.settingsChanged()` removes and re-adds every active rule list on every non-skipped controller without checking whether blocking settings changed: [ContentBlocker.swift:130](desktop/TuffBrowser/Web/ContentBlocker.swift:130). Even changes such as `saveHistory` or `shareUsageStats` take this path.
- **Proposed Fix:** Compare `oldValue` field-by-field. Only update popups, JavaScript, HTTPS, fonts, proxy, cookies, or blocking when their corresponding inputs changed. Give `ContentBlocker.settingsChanged()` an early return unless `blockAds` or the allowlist changed. Also avoid applying cookie policy twice during web-view creation through [WebEngine.swift:228](desktop/TuffBrowser/Web/WebEngine.swift:228) and [WebEngine.swift:314](desktop/TuffBrowser/Web/WebEngine.swift:314).
- **Expected Impact:** **High** with many awake tabs and compiled blocker lists; otherwise **Medium**. Settings interactions should stop causing unrelated WebKit work.
- **Effort & Risk:** **Low–Medium**. The main risk is missing a live-update dependency; explicit field-to-updater mapping and tests reduce that risk.
- **How to Verify:** Instrument counts of `applyLiveSettings`, rule-list `add`/`remove`, and cookie-policy setters. Toggle Save History and usage statistics while running `hitch`; there should be no web-view reconfiguration. Then test each actual privacy setting independently.

##### 4. Session restore is synchronous, and pinned history is serialized twice

- **Category:** UI Speed / RAM.
- **Evidence:** `BrowserState.readSession()` synchronously reads and decodes `session.json`, then removes/copies its backup at [BrowserState.swift:1734](desktop/TuffBrowser/Model/BrowserState.swift:1734). This is reached from `restore()` before the window opens. The code itself notes that sessions can be megabytes at [BrowserState.swift:1653](desktop/TuffBrowser/Model/BrowserState.swift:1653). Additionally, `saveNow()` writes both legacy `pinned` and current `pinnedItems`, calling `snap` for the same pinned tab in both at [BrowserState.swift:1667](desktop/TuffBrowser/Model/BrowserState.swift:1667). Since `TabSnapshot` includes back/forward `Data`, this duplicates gathering, encoding, file size, and restore-time peak memory.
- **Proposed Fix:** Read/decode the session on a background queue before main-actor model construction; perform backup copying on the ordered session writer before the next save. For the legacy `pinned` compatibility copy, omit `history` while retaining tab identity/URL, or introduce a versioned format that stores each tab once. Current `pinnedItems` retains the full history.
- **Expected Impact:** **High** for large restored sessions; **Medium** ongoing benefit from halving pinned-history serialization. Backup copying also leaves the launch path.
- **Effort & Risk:** **Medium**. Preserve corruption fallback, backup ordering, and the documented older-build compatibility trade-off.
- **How to Verify:** Benchmark cold launch with hundreds of tabs and large interaction states. Compare `session.json` size, restore peak memory using `footprint`/`vmmap`, and main-thread launch time. Round-trip current and older-format sessions and test unreadable-primary recovery.

##### 5. History visit arrays and history-page queries grow without a useful bound

- **Category:** RAM / UI Speed.
- **Evidence:** `HistoryStore.record` appends every visit to `HistoryEntry.visitDates` at [Stores.swift:136](desktop/TuffBrowser/Model/Stores.swift:136). The existing `limit = 20000` limits unique pages during `saveNow`, not total visit timestamps: [Stores.swift:393](desktop/TuffBrowser/Model/Stores.swift:393). `browse()` expands every visit into a new `HistoryEntry`, filters, then sorts the entire result before taking a 200-item page at [Stores.swift:222](desktop/TuffBrowser/Model/Stores.swift:222). `overview()` separately scans all visits and time ranges at [Stores.swift:242](desktop/TuffBrowser/Model/Stores.swift:242). These run synchronously from `InternalPageHandler`’s `history.list` handling at [InternalPages.swift:237](desktop/TuffBrowser/Web/InternalPages.swift:237).
- **Proposed Fix:** Introduce a per-profile flat visit index sorted newest-first, with an explicit global retention cap. Keep the dictionary for page metadata, use binary search for date ranges, and paginate without constructing all matching entries. A bounded flat index is a smaller first step than replacing the whole store with SQLite.
- **Expected Impact:** **High** for long-lived or imported histories: bounded resident visit data, smaller JSON writes, and much cheaper history pages.
- **Effort & Risk:** **Medium–High**. Retention semantics, `chrome.history.getVisits`, deletion, imports, and Firefox Sync visit merging need compatibility tests.
- **How to Verify:** Use fixtures with 20,000 pages and hundreds of thousands/millions of visits. Measure `footprint`, JSON size, `history.list` latency, and `hitch` while opening/searching History. Run existing history/sync tests and test deleting a single visit.

##### 6. Command-bar typing repeatedly scans and allocates across the whole history

- **Category:** UI Speed.
- **Evidence:** `CommandBarView.refresh` runs synchronously on each text change at [CommandBar.swift:256](desktop/TuffBrowser/CommandBar/CommandBar.swift:256). It can call both `HistoryStore.hostCompletion` and `HistoryStore.search` in one refresh at [CommandBar.swift:439](desktop/TuffBrowser/CommandBar/CommandBar.swift:439) and [CommandBar.swift:511](desktop/TuffBrowser/CommandBar/CommandBar.swift:511). Both scan all profile entries; `search` lowercases host, URL, and title and sorts all matches at [Stores.swift:321](desktop/TuffBrowser/Model/Stores.swift:321). `BookmarkStore.search` also flattens and sorts on every query at [Bookmarks.swift:97](desktop/TuffBrowser/Model/Bookmarks.swift:97). Remote suggestions are debounced, but local work is not.
- **Proposed Fix:** Maintain per-profile normalized search records and host visit counts when history changes. Reuse normalized fields rather than lowercasing URLs/titles per keystroke, maintain a small bounded match set instead of sorting all hits, and asynchronously resolve icons. If needed, evaluate an immutable snapshot off-main with generation checks similar to the existing remote request cancellation.
- **Expected Impact:** **High** near the 20,000-page limit or with large bookmark imports; **Medium** otherwise. This directly targets typing latency.
- **Effort & Risk:** **Medium**. Indexes must update correctly after imports, deletion, profile moves, and sync.
- **How to Verify:** Type a fixed ten-character query into a large synthetic history/bookmark set. Measure per-keystroke main-thread time and `hitch` p95/p99. Compare suggestion ordering and deletion behavior against the current implementation.

##### 7. Several page-scoped native collections lack page teardown

- **Category:** RAM.
- **Evidence:**
  - `ExtensionContentScripts` stores `UserScriptPort` values containing a strong `WKFrameInfo` at [ExtensionContentScripts.swift:51](desktop/TuffBrowser/Extensions/ExtensionContentScripts.swift:51) and inserts them at [ExtensionContentScripts.swift:335](desktop/TuffBrowser/Extensions/ExtensionContentScripts.swift:335). They are removed on explicit disconnect or extension unload, but there is no page-navigation/closed-tab cleanup.
  - `ExtensionMenus.captures` stores strings and selection text keyed by `ObjectIdentifier(webView)` at [ExtensionMenus.swift:471](desktop/TuffBrowser/Extensions/ExtensionMenus.swift:471), with no removal path.
  - `WebNotifications.routes` retains each route’s frame at [WebNotifications.swift:35](desktop/TuffBrowser/Web/WebNotifications.swift:35) and [WebNotifications.swift:141](desktop/TuffBrowser/Web/WebNotifications.swift:141), normally removing it only on close, click, or dismissal.
- **Proposed Fix:** Add `pageGone(_ webView:)` cleanup to these components and invoke it alongside the existing `ExtensionExternalMessaging.pageGone` calls in `didCommit` and `tearDownWebView`: [Tab+Web.swift:294](desktop/TuffBrowser/Web/Tab+Web.swift:294), [Tab.swift:553](desktop/TuffBrowser/Model/Tab.swift:553). Disconnect user-script ports with the expected event, clear menu captures, and drop notification routes whose page can no longer receive events. Prune entries whose weak web view is nil as a secondary safeguard.
- **Expected Impact:** **Medium** over long sessions involving user scripts, context-menu listeners, or notifications. It also prevents stale menu data if an `ObjectIdentifier` is reused.
- **Effort & Risk:** **Low–Medium**. Preserve extension disconnect ordering and define deliberately that clicks on notifications from destroyed pages have no page callback.
- **How to Verify:** Stress repeated port creation/navigation/close and notification creation/navigation. Use Xcode Memory Graph, `vmmap`, and debug collection counts to show that frames and route/capture/port entries return to baseline.

##### 8. The extension-store bridge combines a document-wide observer with polling

- **Category:** Webpage Speed.
- **Evidence:** `ExtensionStoreBridge` is correctly URL-scoped to two stores at [ExtensionBridge.swift:245](desktop/TuffBrowser/Extensions/ExtensionBridge.swift:245). However, its page script runs `render()` from a subtree-wide `MutationObserver` on `document.documentElement` and every second via `setInterval` at [ExtensionBridge.swift:408](desktop/TuffBrowser/Extensions/ExtensionBridge.swift:408). `render()` calls button searches and other DOM work at [ExtensionBridge.swift:369](desktop/TuffBrowser/Extensions/ExtensionBridge.swift:369); `labelNode` can traverse every descendant of the cloned button. This conflicts with the project’s “no document-wide MutationObserver” rule.
- **Proposed Fix:** Remove the one-second polling loop, observe the nearest stable install-button container rather than the entire document, and coalesce observer callbacks to one `requestAnimationFrame`. Before doing DOM writes, compare the current extension ID, original button identity, and desired label. Use the existing same-document navigation callback to re-evaluate after store SPA navigation.
- **Expected Impact:** **Medium** on Chrome Web Store and Firefox Add-ons pages; no effect elsewhere because of existing URL patterns.
- **Effort & Risk:** **Low–Medium**. Store markup and SPA navigation need manual coverage; a narrow observer must still notice button replacement.
- **How to Verify:** Use the bare-`WKWebView` Speedometer harness with this script added alone, plus a store-page DOM-mutation stress fixture. Count `render()` calls and measure long tasks. Verify install/remove state, button replacement, and navigation between extensions.

##### 9. Large tab lists and high-frequency gestures invalidate too much UI

- **Category:** UI Speed.
- **Evidence:** `SpacePage` uses `ScrollView` + `VStack`, constructing every visible regular tab row at [SidebarView.swift:561](desktop/TuffBrowser/Sidebar/SidebarView.swift:561), particularly [SidebarView.swift:598](desktop/TuffBrowser/Sidebar/SidebarView.swift:598). During a split drag, `SplitDivider` calls `setSplitFraction` on every gesture update at [RootView.swift:333](desktop/TuffBrowser/Window/RootView.swift:333); that mutates observed `Space.split` at [BrowserState.swift:871](desktop/TuffBrowser/Model/BrowserState.swift:871), which the sidebar also reads while constructing split rows. Similarly, `updateSwipe` changes `pagerPosition` per scroll event at [BrowserState.swift:1342](desktop/TuffBrowser/Model/BrowserState.swift:1342), while `RootView` derives its tint and environment accent from it at [RootView.swift:27](desktop/TuffBrowser/Window/RootView.swift:27) and [RootView.swift:114](desktop/TuffBrowser/Window/RootView.swift:114).
- **Proposed Fix:** Use a `LazyVStack` for the long regular-tab section while preserving pinned/drop-zone structure. Keep split fraction in gesture-local or page-layout-only state during the drag, committing `Space.split` at the end. Isolate pager offset and blended tint into child views so a swipe does not reevaluate the entire root and replace a globally observed environment value each frame.
- **Expected Impact:** **Medium–High** with hundreds of tabs or multiple spaces; **Medium** for split resizing on ordinary sessions.
- **Effort & Risk:** **Medium**. Lazy rows can alter drag/drop and transition behavior; split state must remain correct if the gesture is cancelled.
- **How to Verify:** Use 500 synthetic tabs and several spaces. Run `swipeanim`, split-divider drags, and sidebar resizing under `hitch`; inspect SwiftUI view counts and `layers` output. Exercise row drag/drop, folders, split pairing, and restoration.

##### 10. Blocker startup and refresh still put source reading, hashing, and saving on the main actor

- **Category:** Webpage Speed / UI Speed.
- **Evidence:** `ContentBlocker.attach()` calls `start()` from web-view setup at [ContentBlocker.swift:76](desktop/TuffBrowser/Web/ContentBlocker.swift:76). `AdvancedContentBlocker.start` synchronously reads three cached JS sources through `read(from:)` at [AdvancedContentBlocker.swift:25](desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:25) and [AdvancedContentBlocker.swift:127](desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:127). During refresh, `refreshIfNeeded` explicitly returns to `MainActor` for `advanced.activate` and `build` at [ContentBlocker.swift:182](desktop/TuffBrowser/Web/ContentBlocker.swift:182). `activate` rebuilds scripts and writes them to disk at [AdvancedContentBlocker.swift:59](desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:59), while `build` computes SHA-256 over all list text on the main actor at [ContentBlocker.swift:228](desktop/TuffBrowser/Web/ContentBlocker.swift:228).
- **Proposed Fix:** Read cached sources, hash downloaded lists, compact/construct JS source strings, and compare source fingerprints off-main. Persist source files on a utility queue. Keep only `WKUserScript` attachment/removal and controller mutation on the main actor. Skip activation entirely when downloaded sources are unchanged.
- **Expected Impact:** **Medium**, concentrated around first-tab creation and twice-daily updates. It avoids periodic stalls without changing rule matching.
- **Effort & Risk:** **Medium**. New web views created before cached sources finish loading must receive scripts once activation completes; controller updates must stay serialized.
- **How to Verify:** Benchmark first `timeopen` with a populated blocker cache and force a refresh while running `hitch`. Confirm identical rule/script fingerprints and blocking behavior. Keep the existing bare-webview Speedometer suites as the regression check.

##### 11. A stalled extension relay can accumulate an unbounded event queue

- **Category:** RAM.
- **Evidence:** `EventRelay.send` appends every full event payload to `pending` at [ExtensionEventPush.swift:188](desktop/TuffBrowser/Extensions/ExtensionEventPush.swift:188). `deliverNext()` cannot drain until the hidden relay is ready at [ExtensionEventPush.swift:199](desktop/TuffBrowser/Extensions/ExtensionEventPush.swift:199). On an evaluation error it marks the relay not ready and reloads without removing the in-flight event at [ExtensionEventPush.swift:207](desktop/TuffBrowser/Extensions/ExtensionEventPush.swift:207). Unlike `held`, which has `heldLimit`, `pending` has no cap.
- **Proposed Fix:** Add a per-relay queue limit and explicit overload policy: drop oldest events with a diagnostic, or drop/coalesce only event types whose semantics allow it. Bound retries for a permanently failing page and clear stale entries on reload/stop.
- **Expected Impact:** **Medium** when an extension worker or relay hangs; otherwise no change. Converts an unbounded leak into bounded backlog behavior.
- **Effort & Risk:** **Low–Medium**. Dropping ordered events is a compatibility trade-off; per-event policies need care.
- **How to Verify:** Use a test relay that never becomes ready, send tens of thousands of representative events, and confirm stable `footprint` and queue count. Then restore readiness and verify recovery and documented loss behavior.

##### 12. Favicon-derived caches lack deterministic limits

- **Category:** RAM.
- **Evidence:** `FaviconColors.cache` is an `NSCache<NSImage, Entry>` with neither `countLimit` nor `totalCostLimit` at [FaviconColors.swift:11](desktop/TuffBrowser/Support/FaviconColors.swift:11). `palette(for:)` inserts every new image at [FaviconColors.swift:16](desktop/TuffBrowser/Support/FaviconColors.swift:16), and selected favourite tiles call it at [SidebarView.swift:411](desktop/TuffBrowser/Sidebar/SidebarView.swift:411). Separately, `FaviconStore.fetched` gains one string/date entry per icon key at [Stores.swift:849](desktop/TuffBrowser/Model/Stores.swift:849) and is never pruned.
- **Proposed Fix:** Give the color cache a small count limit, and replace `fetched` with a bounded LRU or prune it alongside page-cache compaction. NSCache may evict under pressure, but an explicit bound makes ordinary behavior predictable.
- **Expected Impact:** **Low–Medium**, mostly for long sessions and sites that repeatedly replace favicons.
- **Effort & Risk:** **Low**. A small cache may occasionally recompute a palette or re-stat an icon file.
- **How to Verify:** Drive thousands of distinct favicon updates through a selected favourite. Track cache counts and process memory with `footprint`; ensure frequently reused icons still hit the cache.

##### 13. Native download progress updates are not coalesced

- **Category:** UI Speed.
- **Evidence:** `DownloadManager.attach` observes `completedUnitCount` and dispatches every update to the main queue, assigning observed `fraction`, `bytesReceived`, and `totalBytes` at [Stores.swift:1091](desktop/TuffBrowser/Model/Stores.swift:1091). `DownloadsButton` reads `overallFraction` at [SidebarView.swift:1830](desktop/TuffBrowser/Sidebar/SidebarView.swift:1830), and open popover rows read progress and byte counts at [SidebarView.swift:1982](desktop/TuffBrowser/Sidebar/SidebarView.swift:1982). Fast downloads can therefore invalidate native views much more frequently than the existing one-second speed sampler.
- **Proposed Fix:** Keep transfer bookkeeping separate from display state. Coalesce observed display properties to roughly 10 Hz for bars and one second for textual byte/rate values, with immediate updates on start, pause, failure, and completion. Avoid assignments when the displayed value did not change.
- **Expected Impact:** **Medium** during fast or multi-connection downloads; no impact when idle.
- **Effort & Risk:** **Low–Medium**. Final values must flush immediately, and extension events should retain their existing semantics.
- **How to Verify:** Download a large file from a controlled local server while recording `hitch` and SwiftUI update counts. Confirm final byte counts, progress, pause/resume, and extension events remain exact.

##### 14. Sync performs substantial pure CPU work on `MainActor`

- **Category:** UI Speed.
- **Evidence:** `SyncManager` is `@MainActor` at [SyncManager.swift:150](desktop/TuffBrowser/Sync/SyncManager.swift:150). Every session-save notification calls `sidebarSaved()` at [SyncManager.swift:228](desktop/TuffBrowser/Sync/SyncManager.swift:228), which builds a sidebar snapshot, projects all records, serializes them with sorted keys, and hashes them at [SyncManager.swift:253](desktop/TuffBrowser/Sync/SyncManager.swift:253) and [SyncSpaces.swift:97](desktop/TuffBrowser/Sync/SyncSpaces.swift:97). Sync runs also decrypt/encrypt and parse/serialize records through `Session.decrypt` and `Session.encrypt` at [SyncManager.swift:516](desktop/TuffBrowser/Sync/SyncManager.swift:516), inside main-actor sync engines.
- **Proposed Fix:** Move projection, digesting, bookmark/tree merging, and record crypto over immutable snapshots to detached workers. Return result values to the main actor for store/state application. Cache record digests by stable ID and content so unchanged records are not repeatedly serialized after every session save.
- **Expected Impact:** **Medium–High** for signed-in users with large accounts or tab sets; no effect when signed out.
- **Effort & Risk:** **High**. Actor boundaries, unknown-field preservation, incoming-wins semantics, and state generations require careful handling.
- **How to Verify:** Use `fake-sync-server.py` with large bookmark/sidebar/history fixtures. Record `hitch` during initial and incremental syncs and run the existing Sync/SidebarSync suites. Confirm byte-for-byte record preservation and no repeated uploads.

##### 15. Active tab capture performs JPEG and Base64 work at video cadence

- **Category:** Webpage Speed / RAM, conditional on active capture.
- **Evidence:** `ExtensionCapture.captureFrame` snapshots a tab and calls `encodeFrame` from the snapshot callback at [ExtensionCapture.swift:208](desktop/TuffBrowser/Extensions/ExtensionCapture.swift:208). `encodeFrame` allocates a bitmap, draws, JPEG-encodes, and Base64-encodes at [ExtensionCapture.swift:505](desktop/TuffBrowser/Extensions/ExtensionCapture.swift:505). The page-side pump requests these at up to 30 fps, defaulting to 15 fps, at [ExtensionCapture.swift:575](desktop/TuffBrowser/Extensions/ExtensionCapture.swift:575).
- **Proposed Fix:** First move resize/JPEG/Base64 conversion to a serial background pipeline with latest-frame-only backpressure and capture-generation cancellation. For a larger improvement, expose encoded frames through a binary internal URL fetch instead of embedding Base64 in script-message replies.
- **Expected Impact:** **High** while capture is active, especially at 1080p/30 fps; zero ordinary-browsing impact.
- **Effort & Risk:** **Medium–High**. Frame ordering, stale frames after Stop, memory lifetime, and image quality need validation.
- **How to Verify:** Capture an animated 1080p tab at 15/30 fps. Measure main-thread time, CPU, memory high-water mark, achieved frame rate, and prompt Stop cleanup using Instruments and `footprint`.

##### 16. Bundle size: run one `-Osize` experiment before pursuing resources

- **Category:** Bundle Size.
- **Evidence:** Release already uses ARM64-only, dead-code stripping, whole-module `-O`, and stripping at [project.yml:9](desktop/project.yml:9) and [project.yml:100](desktop/project.yml:100). The existing Release app measures approximately **13 MB**, with **11 MB executable** and **1.9 MB resources**. `size -m` shows approximately **8.71 MB of `__text`**, so code dominates. `Assets.car` is 1.7 MB and the public suffix list is only 148 KB. Flint is a static library package at [Package.swift:7](desktop/Vendor/Flint/Package.swift:7); its local `.build` output is not shipped in the app.
- **Proposed Fix:** A/B test `SWIFT_OPTIMIZATION_LEVEL = -Osize` for Release, retaining whole-module compilation and the existing dSYM. Adopt only if both binary size and runtime benchmarks improve or remain neutral. Do not replace the intentional ARM64-only setting or spend initial effort removing necessary icons.
- **Expected Impact:** **Low** and uncertain until measured; code size may fall, but optimization level can also affect speed and inlining.
- **Effort & Risk:** **Low effort, Medium performance risk**. This should be an experiment, not an assumed win.
- **How to Verify:** Produce clean Release builds with `-O` and `-Osize`, compare `make size` and Mach-O sections, then run Speedometer plus `timeopen`/`timeload`. Keep the existing dSYM for symbolized crash reports.

#### Top 10 Highest-ROI Actions

1. **Fix launch-time history loading** — small, localized change that removes duplicate whole-file work.
2. **Make favicon lookup/encoding asynchronous** — helps navigation, restore, command-bar rendering, and disk writes.
3. **Diff privacy settings before updating WebKit/blockers** — low effort and eliminates broad unrelated work.
4. **Preload sessions off-main and stop duplicating pinned history** — improves launch, save cost, and peak memory.
5. **Bound and index history visits** — addresses long-term RAM and expensive History queries together.
6. **Index command-bar local search** — directly improves typing responsiveness at realistic history limits.
7. **Add page teardown for ports, menu captures, and notification routes** — concrete lifecycle fixes with modest effort.
8. **Remove the store bridge’s document-wide observer and polling** — restores the project’s page-cost invariant on two supported stores.
9. **Make tab lists/gesture updates incremental** — largest potential UI win for heavy tab/space usage.
10. **Move blocker source preparation and refresh bookkeeping off-main** — avoids first-tab and periodic update stalls without touching measured filtering wins.

---


## Appendix D: GLM 5.4 (`acpRegistry_qwen_code/glm-5.4(openai)`)

### TuffBrowser — performance, memory and bundle-size audit

Read-only audit of `desktop/` (no files modified). AGENTS.md's measured invariants were read first and are respected: nothing below proposes reverting the opaque window, the `CardShadow` rule, the font restriction, the process-prewarming ban, the single script world, the content-blocker rule split, or the "no per-click/scroll page listeners" rule.

#### Method

- Read the web layer (`WebEngine`, `Tab`, `Tab+Web`, `ContentBlocker`, `AdvancedContentBlocker`, `FilterListParser`, `SiteSettings`, `LiveFavicon`, `PasswordAutofill`, `PageTranslation`), the state/UI layer (`BrowserState`, `Stores`, `DownloadPersistence`, `AppSettings`, `RootView`, `SidebarView`, `TabStrip`, `CommandBar`, `BrowserWindowController`), extension injection (`ExtensionContentScripts`, `ExtensionWebRequestBlocking`, `ExtensionBridge`, `ExtensionManager`), sync (`SyncManager`), launch (`AppDelegate`), and `project.yml` / `Makefile`.
- Where a cost depends on profile size, I measured it against this Mac's real profile (read-only) with a release-compiled `JSONDecoder` script in `/tmp` (deleted afterwards). Those numbers are marked **measured**; everything else is an estimate with a verification step.

**Measured on this profile:** `session.json` 4.7 MB / 61 tabs / 30 closed → 12.2 ms decode. `history.json` 1.6 MB / 4,208 entries → 20.7 ms. `downloads.json` 8.4 MB / 100 entries → 47.0 ms, of which 8.4 MB is six `data:image/…;base64` URLs (largest 3.0 MB). Session history blobs: 60 tabs, 1.72 MB total, 259 KB max. Release app: 13 MB bundle, 11.5 MB binary (`__TEXT` 10.8 MB), ~0.9 MB resources; Flint is 1,855 Swift lines (its 107 MB `.build` is git-ignored).

#### What is already right (leave alone)

- Tab wake/sleep: a web view exists only while a tab is awake; `tearDownWebView` ([Tab.swift:553-591](desktop/TuffBrowser/Model/Tab.swift:553)) drops KVO, delegates and the view; `sleepAfterMinutes` defaults to 30 and `isBusy` protects playing/loading/dialog tabs ([BrowserState.swift:1552-1565](desktop/TuffBrowser/Model/BrowserState.swift:1552)). `TuffWebView.tab` is `weak` ([WebEngine.swift:6](desktop/TuffBrowser/Web/WebEngine.swift:6)); script-message handlers are singletons; `WKContentRuleList`s are shared objects attached per controller.
- Navigation fast paths: `ExtensionWebRequestBlocking.hasRequestInterceptors` / `hasResponseInterceptors` gate the `Task { @MainActor in … }` paths so they cost nothing without a blocking listener ([Tab+Web.swift:120-205](desktop/TuffBrowser/Web/Tab+Web.swift:120)). `refreshHeaderColor` early-returns unless Seamless ([Tab+Web.swift:894-897](desktop/TuffBrowser/Web/Tab+Web.swift:894)). `LiveFavicon` watches `<head>` only and batches at 100 ms; `PasswordAutofill` installs its listeners lazily.
- UI partitioning: `WebCard` pushes fast-changing state into child views (`LinkPreview`, `TranslationHost`, `FindBar`), rows get `selected` from their list, and the sidebar's shadow lives on a separate static `FloatingSidebarBackdrop` ([RootView.swift:423-436](desktop/TuffBrowser/Window/RootView.swift:423)).
- Release build: `-O`, whole-module, deployment post-processing, stripping, dead-code stripping ([project.yml:103-110](desktop/project.yml:103)); `DebugHooks.swift` is wholly `#if DEBUG`.

---

#### Findings

##### A. Webpage Speed

**W1 — Allowlist `Set` rebuilt on every main-frame navigation** — Category: Webpage Speed
- **Evidence:** `ContentBlocker.isAllowed(host:)` builds `Set(AppSettings.shared.privacy.adBlockAllowlist)` per call ([ContentBlocker.swift:100-108](desktop/TuffBrowser/Web/ContentBlocker.swift:100), `Set` at line 104). `ContentBlocker.prepare` calls it from `decidePolicyFor` ([Tab+Web.swift:114](desktop/TuffBrowser/Web/Tab+Web.swift:114)) and `AdvancedContentBlocker.prepare` calls it again for the same navigation ([AdvancedContentBlocker.swift:40-50](desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:40)). Two array copies + two `Set` constructions per navigation, each also reading the whole `privacy` struct out of `AppSettings`.
- **Proposed fix:** Keep `private var allowedHosts: Set<String>` on `ContentBlocker`, rebuilt in `toggleAllowed` and `settingsChanged()`; make `AdvancedContentBlocker.prepare` take the `allowed` boolean from the caller instead of re-deriving it.
- **Expected impact:** Low (microseconds; only matters because it sits on the navigation path).
- **Effort & risk:** Low / none.
- **Verify:** `TUFF_DEBUG_SCRIPT` → `timeopen <url>` before/after (noise-level; this is hygiene, not a win).

**W2 — Filter-list fingerprint hashed on the main actor** — Category: Webpage Speed
- **Evidence:** `build(from:)` is `@MainActor` and computes `Self.fingerprint(texts)` ([ContentBlocker.swift:227-231](desktop/TuffBrowser/Web/ContentBlocker.swift:227)); `fingerprint` does `Data(text.utf8)` + SHA-256 over every list ([303-308](desktop/TuffBrowser/Web/ContentBlocker.swift:303)) — roughly 5–6 MB copied and hashed on the main thread. Runs at launch (when stale) and every 12 h, at an arbitrary moment for the user.
- **Proposed fix:** Compute `fingerprint` inside the `Task.detached(priority: .utility)` in `refreshIfNeeded` (it already runs `download()` there) and pass the hex string into the `MainActor.run` that calls `build`.
- **Expected impact:** Low (one ~10–20 ms main-thread pause removed per refresh).
- **Effort & risk:** Low / none.
- **Verify:** Instruments Time Profiler during a forced refresh (`TUFF_DEBUG_SCRIPT` has no refresh verb; temporarily clear `compiled.json` in a `TUFF_DATA_DIR` profile), look for `SHA256` on the main thread.

**W3 — Site-setting patterns re-parsed per navigation** — Category: Webpage Speed
- **Evidence:** `SiteSettings.entry(for:)` ([SiteSettings.swift:548-556](desktop/TuffBrowser/Web/SiteSettings.swift:548)) falls back to `matchingEntry`, which iterates every stored pattern key and constructs `ContentSettingPattern(pattern:)` for each ([532-540](desktop/TuffBrowser/Web/SiteSettings.swift:532)). It is called from `SiteSettings.apply` in `decidePolicyFor` ([Tab+Web.swift:20](desktop/TuffBrowser/Web/Tab+Web.swift:20)) and again from `applySiteZoom` / `applySiteSound` at commit. Cost scales with how many wildcard/ pattern entries the user has (typically a handful).
- **Proposed fix:** Cache parsed patterns: `private var parsedPatterns: [String: ContentSettingPattern]`, invalidated in `update(key:…)`, `removeSites`, `removeAll`; keep exact-host lookups first as now.
- **Expected impact:** Low (only users with many pattern rules notice).
- **Effort & risk:** Low / none.
- **Verify:** `timeopen` on a site matched only by a pattern, before/after; or a unit test counting `ContentSettingPattern.init` calls via a counter.

**W4 — `WKUserScript`s rebuilt for every new web view** — Category: Webpage Speed / RAM (minor)
- **Evidence:** `WebEngine.makeConfiguration` runs ~13 `install(into:)` calls per tab ([WebEngine.swift:222-288](desktop/TuffBrowser/Web/WebEngine.swift:222)); most create a fresh `WKUserScript` from a string literal (e.g. `LiveFavicon.install` line 17, `PasswordAutofill.install`, `PageTranslator.install`), copying several KB of source each time, plus a new `MessageHandler()` object per config (`WebNotifications.swift:63`).
- **Proposed fix:** Make each script a `static let` (they are immutable; WebKit copies them into the web process anyway) and reuse one handler object per feature.
- **Expected impact:** Low (tens of µs per tab vs ~40 ms process launch). Worth doing only as tidy-up alongside another change.
- **Effort & risk:** Low / none.
- **Verify:** Not separately measurable; `timeopen` unchanged is the success criterion.

##### B. UI Speed & Responsiveness

**U1 — Launch: session and history decoded synchronously on the main thread; history's background load is wasted** — Category: UI Speed (launch)
- **Evidence:** `applicationWillFinishLaunching` calls `mainState.restore()` ([AppDelegate.swift:320-331](desktop/TuffBrowser/App/AppDelegate.swift:320)). `restore()` decodes `session.json` synchronously via `readSession()` ([BrowserState.swift:1734-1743](desktop/TuffBrowser/Model/BrowserState.swift:1734), called at 1759+) — **12.2 ms measured** here — then `HistoryStore.shared.adoptLegacyEntries(profileID:)` (line 1839) calls `ensureLoaded()` ([Stores.swift:91-95](desktop/TuffBrowser/Model/Stores.swift:91)), which reads and decodes all of `history.json` on the main thread — **20.7 ms measured** for 4,208 entries, ~100 ms at the 20,000 cap. That defeats the background read `HistoryStore.init` starts at [Stores.swift:73-79](desktop/TuffBrowser/Model/Stores.swift:73): when it lands, `absorb` returns immediately because `loaded` is already true ([97-99](desktop/TuffBrowser/Model/Stores.swift:97)). `readSession` also copies the 4.7 MB file to `session.backup.json` on every launch (APFS clone, so cheap).
- **Proposed fix:** (1) Make `adoptLegacyEntries` not force the load: store `pendingLegacyProfileID`, and run the adoption inside the completion path right after `absorb` on main (the background read is already in flight). (2) Audit the other `ensureLoaded()` callers hit at launch (`saveNow`, `count`, `topSites` from the command bar's zero-state) so they tolerate "not yet loaded" or wait for the absorb. (3) Optionally start reading `session.json`'s bytes on a utility queue at the top of `applicationWillFinishLaunching` (after `BackupRestore.applyPendingFiles`, which may replace it) and decode on main once the bytes are in; the decode itself is the cheap part here, so this is secondary.
- **Expected impact:** Medium — ~20–100 ms removed from launch-to-first-window for users with large histories; the background read stops being dead work.
- **Effort & risk:** Low–Medium / Low. Legacy adoption only matters for entries saved before per-profile history existed, so deferring it is safe as long as `saveNow` still runs after `absorb`.
- **Verify:** `log stream`/Instruments App Launch template: look for `JSONDecoder` / `HistoryStore.read` on the main thread before `applicationDidFinishLaunching`; or a `TUFF_DEBUG_SCRIPT` timestamp around `showMainWindow()`.

**U2 — Launch and saves: `downloads.json` decoded, re-encoded and rewritten on the main thread; bloated by `data:` URLs** — Category: UI Speed / RAM / disk
- **Evidence:** `DownloadManager.shared` is first created while the window is built (`.environment(DownloadManager.shared)`, [BrowserWindowController.swift:85](desktop/TuffBrowser/Window/BrowserWindowController.swift:85)); its `init` runs `loadSaved()` ([Stores.swift:1053-1056](desktop/TuffBrowser/Model/Stores.swift:1053)), a synchronous read + `JSONDecoder` of the whole file ([DownloadPersistence.swift:42-44](desktop/TuffBrowser/Model/DownloadPersistence.swift:42)) — **47 ms measured** on this profile, before the window appears. The bloat comes from `Saved.url: item.url` ([lines 89, 98](desktop/TuffBrowser/Model/DownloadPersistence.swift:89)): six image saves whose source was a `data:` URL are persisted as 1.8–3.0 MB strings. `saveNow` then re-encodes and atomically rewrites the full 8.6 MB on the main thread ([110-111](desktop/TuffBrowser/Model/DownloadPersistence.swift:110)) on every state change (start, finish, pause, resume). Those strings also stay resident in `DownloadItem.url` (~8.4 MB RSS).
- **Proposed fix:** (a) In `saveNow`, store `url: nil` and `retryable: false` when `item.url?.scheme == "data"` and `absoluteString.utf8.count` exceeds a small limit (e.g. 64 KB) — Retry of a multi-megabyte data URL isn't a feature anyone relies on. (b) Move the encode + atomic write onto a utility queue (snapshot the `[Saved]` array on main, as `HistoryStore.saveNow` does). (c) Load off the main thread with a main-actor merge, or lazily on first access from the downloads page / quit path, since `activeCount` is only needed at quit.
- **Expected impact:** Medium — ~45 ms off launch and ~45 ms + an 8.6 MB write off each download state change on this profile; ~8 MB RSS.
- **Effort & risk:** Low–Medium / Low. (a) changes what Retry can do for data-URL items only; existing entries shrink on the first save.
- **Verify:** `ls -la downloads.json` before/after a save; Instruments File Activity for `downloads.json` writes on the main thread; `footprint` before/after launch.

**U3 — Session save serializes every awake tab's `interactionState` on the main thread, pinned tabs twice** — Category: UI Speed
- **Evidence:** `saveNow` runs `snap` for `s.allPinned` ([BrowserState.swift:1671](desktop/TuffBrowser/Model/BrowserState.swift:1671)) and again inside `pinnedItems` ([1672-1676](desktop/TuffBrowser/Model/BrowserState.swift:1672)), plus regular tabs (1678) and favourites; `snap` calls `Tab.sessionState` → `webView.interactionState` ([Tab.swift:205-210](desktop/TuffBrowser/Model/Tab.swift:205)), a main-thread WebKit serialization. It is scheduled by `tabDidChange` for every title or URL change ([1474](desktop/TuffBrowser/Model/BrowserState.swift:1474), fired from the title KVO at [Tab.swift:604](desktop/TuffBrowser/Model/Tab.swift:604)), by every tab switch ([select, line 393](desktop/TuffBrowser/Model/BrowserState.swift:393)), and by drag/resize gesture ends; the debouncer is 1 s ([line 100](desktop/TuffBrowser/Model/BrowserState.swift:100)). Pages that rewrite their title (chat unread counts, "• Editing") therefore trigger a full gather every second. Blobs here total 1.72 MB across 60 tabs (max 259 KB), so each save costs an estimated 5–30 ms of main-thread encode, more on history-heavy tabs.
- **Proposed fix:** (1) Build a `[ObjectIdentifier: TabSnapshot]` once per save and reuse it for `pinned` and `pinnedItems` — halves the pinned work with zero semantic change. (2) Cache each tab's last `sessionState` and re-read only tabs flagged dirty in `didCommit`, `didSameDocumentNavigation` and the URL KVO: WebKit captures the current page's scroll/form state into the back-forward item when the page is left, so a tab that hasn't navigated since the last save yields the same bytes.
- **Expected impact:** Medium — removes a recurring 10–40 ms stall during normal browsing; grows with tab count.
- **Effort & risk:** Medium / Medium for (2) — if the WebKit assumption is wrong, a restored scroll position could be one save stale. (1) is risk-free on its own.
- **Verify:** Instruments Time Profiler with `hitch start`/`hitch stop <label>` ([DebugHooks.swift:843](desktop/TuffBrowser/Support/DebugHooks.swift:843)) while a title-changing page is open; for (2), `timeopen` a long page, scroll, switch tabs, wait >1 s, relaunch, check scroll restoration and Back/Forward.

**U4 — Command bar scans all of history per keystroke** — Category: UI Speed
- **Evidence:** `refresh(for:)` runs on every keystroke ([CommandBar.swift:424](desktop/TuffBrowser/CommandBar/CommandBar.swift:424)) and calls `hostCompletion` ([Stores.swift:308-318](desktop/TuffBrowser/Model/Stores.swift:308)) and `search` ([321-345](desktop/TuffBrowser/Model/Stores.swift:321)), each a full pass over `entries` that allocates `displayHost.lowercased()`, `absoluteString.lowercased()` and `title.lowercased()` per entry — about 17,000 string allocations per keystroke at this profile's 4,208 entries, ~85,000 at the cap, all on the main thread before the local results render.
- **Proposed fix:** Precompute a lowercase `(host, title, url)` search key per entry when it is created or updated (store it on `HistoryEntry`, `@ObservationIgnored`-style / excluded from `CodingKeys`), and maintain a `[String: Int]` host-visit counter updated in `record`/`delete` so `hostCompletion` is a dictionary walk without allocations. Optionally run `search` off-main on a snapshot and cancel stale results (the remote suggestions already use `fetchTask`).
- **Expected impact:** Medium for large histories (typing latency in the most-used surface); Low for small ones.
- **Effort & risk:** Low–Medium / Low.
- **Verify:** Instruments SwiftUI or Time Profiler while typing in the command bar; compare keystroke-to-render time with a 20k-entry test profile.

**U5 — Sidebar sync re-projects and hashes the whole sidebar on every session save** — Category: UI Speed
- **Evidence:** `SyncManager` observes `BrowserState.didSave` ([SyncManager.swift:228-231](desktop/TuffBrowser/Sync/SyncManager.swift:228)) and runs `sidebarSaved()` ([254-262](desktop/TuffBrowser/Sync/SyncManager.swift:254)), which calls `browser.sidebarSnapshot()`, `SidebarSync.project(...)` and `SidebarSync.digest` for every record — on the main thread, i.e. as often as every second (see U3) whenever a tab title changes, even though the sidebar itself didn't change.
- **Proposed fix:** Add `sidebarDirty` to `BrowserState`, set it in the sidebar-mutating actions (`move`, `pin`, folder and space edits, rename) and cleared in `saveNow`; have `sidebarSaved()` return early when the last save wasn't dirty.
- **Expected impact:** Medium for signed-in users with spaces sync; otherwise none.
- **Effort & risk:** Low / Low (must enumerate the mutating actions carefully; missing one delays a sync until the next sidebar change).
- **Verify:** Time Profiler with a sync account configured and a title-changing page open; `SidebarSync.digest` should disappear from recurring samples.

**U6 — Favicon PNG reads and writes on the main thread at launch and per page load** — Category: UI Speed
- **Evidence:** `Tab.init` calls `FaviconStore.shared.cachedIcon(for:)` for every restored tab ([Tab.swift:186](desktop/TuffBrowser/Model/Tab.swift:186)) → `pageIcon` → `loadPages()` (synchronous `pages.json` decode once, [Stores.swift:612-620](desktop/TuffBrowser/Model/Stores.swift:612)) and `image(forKey:)` → `NSImage(contentsOf:)` per icon ([648-656](desktop/TuffBrowser/Model/Stores.swift:648)). On the write side, `store` and `remember` PNG-encode (`tiffRepresentation` → `NSBitmapImageRep`) and atomically write on the main queue ([849-875](desktop/TuffBrowser/Model/Stores.swift:849)). Small 64 px images, so ~0.1–0.3 ms each — an estimated 10–30 ms at launch for 60–100 tabs, and ~1–3 ms per page load.
- **Proposed fix:** Load icon bytes on a utility queue and build the `NSImage` on main (`NSImage(data:)` is cheap; the file read is what to move), writing PNGs on the same queue. Alternatively defer restored-tab icons until the row first needs them (`TabRow` already re-renders when `favicon` changes).
- **Expected impact:** Low–Medium at launch; Low per page load.
- **Effort & risk:** Low / Low.
- **Verify:** File Activity template at launch filtered to `Caches/…/favicons`; `hitch start`/`hitch stop` around restore.

##### C. RAM

**R1 — No response to memory pressure** — Category: RAM
- **Evidence:** The only unloading of background tabs is the 60 s timer → `sleepIdleTabs()` with a 30-minute default ([BrowserState.swift:1552-1565](desktop/TuffBrowser/Model/BrowserState.swift:1552), timer at 1546-1550). Nothing observes system memory pressure (no `didReceiveMemoryWarning` / memory-pressure source anywhere in `desktop/TuffBrowser`). With a dozen heavy tabs awake, Tuff waits up to 30 minutes before giving memory back while the system swaps.
- **Proposed fix:** Add a `DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])` (or `NSApplication.didReceiveMemoryWarningNotification`) handler on the main actor that runs the same `sleep()` path as `sleepIdleTabs` with a shorter cutoff (e.g. 5 minutes, 0 on `.critical`), keeping the `isOnScreen` / `isBusy` / `checkUnsavedInput` guards.
- **Expected impact:** Medium when memory is tight (web processes are the dominant footprint); zero otherwise.
- **Effort & risk:** Low / Low — it reuses the proven sleep path.
- **Verify:** `footprint Tuff` (or `vmmap --summary`) with 20 awake tabs, then `memory_pressure -S -l critical` in another terminal and watch awake-tab count and footprint drop.

**R2 — `data:` download URLs kept resident** — covered by U2(a): ~8.4 MB of this profile's RSS is base64 image text in `DownloadItem.url`.

**R3 — Estimated per-tab baseline is already minimal; no duplicate `WKWebViewConfiguration`/`WKContentRuleList` objects found.** `WKProcessPool` is the shared default, each tab owns one configuration/controller (required for per-tab message handlers), and rule lists are looked up once and shared. The remaining per-awake-tab cost is WebKit's (one web content process per site), which only sleep addresses.

##### D. Bundle Size

**B1 — Already lean; one optional experiment** — Category: Bundle Size
- **Evidence:** Release settings in [project.yml:103-110](desktop/project.yml:103) enable whole-module `-O`, `DEPLOYMENT_POSTPROCESSING`, `STRIP_INSTALLED_PRODUCT`, `COPY_PHASE_STRIP`, `STRIP_STYLE: non-global`; `DEAD_CODE_STRIPPING` at line 15. `make size` ([Makefile:50-52](desktop/Makefile:50)) reports 13 MB app / 11.5 MB binary, of which `__TEXT` is 10.8 MB (code plus the embedded JS scripts; `ExtensionCompat.swift` alone is 245 KB of shim that is injected by manifest patching, so it must ship). Resources are ~0.9 MB (app icon, eight search-engine PNGs, `public_suffix_list.dat`). `DebugHooks.swift` is `#if DEBUG` end to end, so it is not in the binary.
- **Proposed action:** Nothing required. If a few hundred KB matter, try `STRIP_STYLE: all` for one release build and compare `make size`; do **not** switch to `-Osize` — page and UI speed are the priorities and the binary is already small for its feature set.
- **Expected impact:** Low. **Effort & risk:** Low / Low (verify the app still launches and extension shims resolve — Swift metadata is not affected by symbol stripping).
- **Verify:** `make release && make size`; launch the release build and load one extension.

---

#### Top 10 Highest-ROI Actions

1. **U2(a)** — Stop persisting multi-megabyte `data:` URLs in `downloads.json` ([DownloadPersistence.swift:89,98](desktop/TuffBrowser/Model/DownloadPersistence.swift:89)). Cuts a measured 47 ms launch decode and every later save to ~1 ms, 8.6 MB of disk writes and ~8 MB RSS. Low effort.
2. **U1** — Stop `adoptLegacyEntries` from forcing the synchronous history decode at launch ([BrowserState.swift:1839](desktop/TuffBrowser/Model/BrowserState.swift:1839) → [Stores.swift:91](desktop/TuffBrowser/Model/Stores.swift:91)). Removes a measured 21 ms (up to ~100 ms at the cap) before the first window and makes the existing background read useful.
3. **U3(1)** — Snapshot each tab once per session save instead of twice for pinned tabs ([BrowserState.swift:1671-1676](desktop/TuffBrowser/Model/BrowserState.swift:1671)). Risk-free, halves the recurring main-thread `interactionState` work.
4. **R1** — Sleep eligible background tabs on a memory-pressure warning instead of waiting for the 30-minute timer. Biggest footprint lever for heavy sessions; reuses `sleepIdleTabs`.
5. **U3(2)** — Re-read `interactionState` only for tabs that navigated since the last save. Removes a recurring 10–40 ms main-thread stall that fires every second while any page changes its title.
6. **U4** — Precompute lowercase search keys and a host-visit counter in `HistoryStore` so command-bar keystrokes stop allocating ~17k strings on the main thread.
7. **U2(b,c)** — Move `downloads.json` encode/write off the main thread and load it lazily or off-main ([DownloadPersistence.swift:42-44,110-111](desktop/TuffBrowser/Model/DownloadPersistence.swift:42)).
8. **U5** — Gate `SyncManager.sidebarSaved()` on a `sidebarDirty` flag so sync stops re-hashing the sidebar on every debounced save.
9. **U6** — Move favicon file reads/writes off the main thread (`FaviconStore.image(forKey:)`, `store`, `remember`).
10. **W2 + W1 + W3** — Move the filter-list SHA-256 into the detached task, cache the allowlist `Set`, and cache parsed site-setting patterns. Small individually; together they take the remaining avoidable work off the navigation path and the 12-hourly rebuild.

**Not recommended:** anything that reverts the AGENTS.md invariants, `-Osize`, or further content-rule-list restructuring — the content blocker's measured design (separate generic list, document-load-only site rules, compacted uBO Lite literals) is already the right trade-off, and its three all-frame `.atDocumentStart` scripts ([AdvancedContentBlocker.swift:83-96](desktop/TuffBrowser/Web/AdvancedContentBlocker.swift:83)) are the inherent price of uBO Lite's scriptlets and procedural cosmetics.

---
