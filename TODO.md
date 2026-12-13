# Tuff — TODO

Everything still left to do, consolidated from `TODOS.md`, `TODO_EXTENSIONS.md`, `PERFORMANCE_PLAN.md`, and `BUGS.md`. Completed work lives in [DONE.md](DONE.md).

## How to use this list

- Pick an unchecked item, implement and verify it, then move it to [DONE.md](DONE.md) with a brief note and date.
- **Follow `AGENTS.md`:** custom `Prompt` cards only (never `NSAlert`), keep the window opaque unless Glass is on, no `.shadow` on web-view or blurred-backdrop containers, don't re-enable WebKit process prewarming/cache, don't grant user-installed fonts to pages.
- Test with the debug harness: `TUFF_DATA_DIR=… TUFF_DEBUG_SCRIPT="…" Tuff.app/Contents/MacOS/Tuff` (see `Support/DebugHooks.swift`). `TUFF_EXT_DEBUG=1` forwards an extension's background console and uncaught errors to the log.
- Priority tags: **[P1]** high-value · **[P3]** minor/edge · **[BUG]** correctness · **[PERF]** performance/bundle · **[WONTFIX]** engine limitation / docs only.

---

## Features — P1 (ready to build)

- [ ] **[P1]** **Actions in the command bar.** Type "reader", "split", "new space", "clear history" or
      "settings: passwords" in ⌘T / ⌘L and run it (Arc, Zen, Vivaldi, Dia). Add a `Suggestion.Kind.action`
      built by walking `NSApp.mainMenu`, as `ShortcutsPage` already does (`Settings/SettingsView.swift`),
      plus spaces, profiles and settings pages; show each shortcut as a `KeyHint`. Effort S–M.
- [ ] **[P1]** **Peek: open a link in a card over the page.** Shift-click (or the right-click menu) opens
      the link in a floating card; Esc closes it, buttons send it to a new tab or to split view (Arc
      Peek, Zen Glance). A temporary `Tab` drawn over `RootView` with `CardShadow`. Shift-click without ⌘
      is unused (`Web/Tab+Web.swift`). Effort M.
- [ ] **[P1]** **A real archive for tabs closed automatically.** A searchable "Archived" list, kept 30
      days and found by the command bar (Arc, Zen). The setting already promises "an automatic archive"
      (`Settings/SettingsView.swift`), while `closeIdleTabs` currently skips `closedTabs`. Show it as a
      section of `tuff://history`. Effort S–M.
- [ ] **[P1]** **AppleScript support.** Raycast, Alfred, Hookmark and time trackers read the current
      tab's address and title, list tabs and open pages (Safari, Chrome, Arc). An `.sdef`,
      `NSAppleScriptEnabled`, and small `NSScriptCommand` classes over `BrowserState`; no entitlement
      needed. Effort M.

---

## Features — P1 (blocked or major architecture)

- [ ] **[P1]** **Passkeys / WebAuthn.** Third-party `WKWebView` browsers need Apple's
      `com.apple.developer.web-browser.public-key-credential` entitlement (Developer ID + a request
      to Apple). Without it passkeys and security keys fail on most sites. Test on webauthn.io.
      Until then, `Web/Passkeys.swift` stops WebKit claiming passkey support (`getClientCapabilities`),
      which prevents redirect loops while keeping passkey extensions (e.g. 1Password) working; the
      script turns itself off automatically once the entitlement arrives.
- [ ] **[P1]** **More than one normal window.** Arc and Zen users keep a second window on another display.
      Currently Tuff uses a single normal browser window (plus Incognito windows); see `windows.*` note
      under Limitations below.

---

## Features — P3

- [ ] **[P3]** **Web Push** (notifications currently only arrive while Tuff is running).
- [ ] **[P3]** **A quick "save for later" / bookmarks manager** (favourites, pinned tabs, and the horizontal bookmarks bar cover most of it).
- [ ] **[P3]** **Localization** (no strings are localizable yet).

---

## Bugs (blocked on WebKit)

- [ ] **[BUG]** **`finishInstall` hardcoded 800 ms teardown sleep** (`Extensions/ExtensionManager.swift`) —
      replace with a deterministic wait (completion/callback) to avoid the race on slow machines.
      Looked at 2026-11-17: WebKit has no public signal for the old background worker going away
      (`unload` returns at once; `isLoaded` flips immediately), so there is nothing to wait on yet.

---

## Optional / Conditional Performance & Bundle Experiments

From the multi-model performance audit (17/19 items completed in [DONE.md](DONE.md)):

- [ ] **[PERF]** **Per-host main-frame scriptlet bundles in Swift.** Only pursue if the completed
      `AdvancedContentBlocker` changes (single content world + hostname pre-index) still leave measurable
      Speedometer / news-site overhead.
- [ ] **[PERF]** **A/B experiment: `LLVM_LTO: YES_THIN` and `-Osize`.** Benchmark `make size`, Speedometer,
      `FilterListParser`, and torrent throughput; only keep if runtime speed is neutral or faster.

---

## Docs / Limitations / Won't Fix

### Documentation items
- [ ] **[WONTFIX]** Document **No Widevine (FairPlay only)** clearly for users / extensions.
- [ ] **[WONTFIX]** Document **Single browser window** `windows.*` semantics (unless multi-window is built).

### Known limitations (not bugs to chase)
- **uBO's block page still says "Close this window" instead of "Go back."** Its own page history is
  only one entry long because WebKit can't carry history into an extension's web view. Tuff's Back
  (button, `⌘[`, `tabs.goBack`) returns to the previous page, but uBO's button closes the tab.
- **Some shortcuts go to the page first, on purpose.** Pages can handle `⌘1–9`, `⌥⌘←/→`, `⌘S`, `⌘F`,
  `⌘[` / `⌘]` and `⌘P` before Tuff gets them. Web editors rely on these, and Chrome doesn't reserve
  them either. If one ever needs reserving, add it to `BrowserWindowController.isReserved`.

### Extension APIs — Won't do
Inert where extensions might touch them at startup:
- **ChromeOS only:** `audio`, `certificateProvider`, `documentScan`, `enterprise.*`, `fileBrowserHandler`,
  `fileSystemProvider`, `input.ime`, `loginState`, `platformKeys`, `printerProvider`, `printing`,
  `printingMetrics`, `systemLog`, `vpnProvider`, `wallpaper`, most of `accessibilityFeatures`,
  `idle.getAutoLockDelay`, `power.reportActivity`, the `system.display` setters and calibration,
  `ttsEngine`'s language-pack events and `sendTtsAudio`.
- **Chrome Apps:** `app.*`, `sockets`, `serial`, `usb`, `bluetooth`, `fileSystem`, `management.launchApp`,
  `createAppShortcut`, `setLaunchType`, `generateAppForLink`.
- **Dev channel only or never shipped:** `processes`, `declarativeWebRequest`.
- **Firefox privileged:** `trial.ml`, `geckoProfiler`, `telemetry`, `normandyAddonStudy`, `urlbar`,
  `activityLog`, `networkStatus`.
- **Removed from Firefox:** `proxy.register` / `unregister`.
- **ChromeOS kiosk apps only:** `runtime.restart`, `runtime.restartAfterDelay`, `runtime.onRestartRequired`.

### Performance ideas explicitly rejected
- **Exception bucketing across `FilterListParser` chunks** — high over-blocking risk for marginal gain once dedup + 140k list sizing cuts list count.
- **Blindly switching Release to `-Osize`** — not worth risking runtime speed for 1–2 MB on a 13 MB app.
- **Immediate SQLite rewrite of `HistoryStore`** — high effort / sync migration risk when precomputed search keys + capped `visitDates` deliver almost all the UI/RAM gain.
- **Reverting any `AGENTS.md` invariant** (opaque windows, `CardShadow`, font restriction, no WebKit prewarming/process cache, separate generic-hide list, document-only site triggers).

---

## Not Yet Audited

Areas skipped in the 2026-12-10 six-reviewer audit and still worth a dedicated review pass:
- Content blocker (`FilterListParser`, `GenericHiding`, `AdvancedContentBlocker`)
- `declarativeNetRequest` (`ExtensionDNR`)
- Side-panel bridge permissions
- `ExtensionEventPush` internals
- `SitePermissions` storage
- `PageTranslation`
- Most of spaces sync (`SyncSpaces` `plan` / `project` / `match`, `SyncSpaces+Browser.swift`, `ExtensionSyncStorage.merge`)
- Reader, PDF, Screenshot, and `ImageConversion`
