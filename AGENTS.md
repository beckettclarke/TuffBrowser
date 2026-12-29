# Tuff (TuffBrowser)

Before committing or opening a pull request, read [`CONTRIBUTING.md`](CONTRIBUTING.md).

## Monorepo layout

- `desktop/` — macOS browser app (`TuffBrowser/`, `TuffBrowserTests/`, `Vendor/Flint`, `project.yml`, `scripts/`, `Makefile`).
- `website/` — static multi-page website (`index.html`, `features.html`, `extensions.html`, `privacy.html`, `download.html`, `downloaded.html`, `styles.css`, `site.js`, `assets/`). Run locally with `make web`.
- `branding/` — shared brand artwork (`TuffBrowser Logo.svg`, `TuffBrowser Icon 1k.png`, `TuffBrowser Icon 556p.png`, `favicon.png`). Sync copies to the website with `make website-assets`.
- `mobile/` — the iPhone / iPad app: `mobile/PLAN.md` has the plan and what was decided.
- `shared/TuffKit/` — Swift files both apps compile into their own target (a source folder, not a
  module: nothing needs `public`). Shared code uses Foundation, WebKit, CryptoKit and the like, never
  AppKit, UIKit or SwiftUI views, and nothing from one app except what `shared/HostContract.swift`
  lists (e.g. `Paths`). `make shared-check` type-checks the folder alone for iOS and macOS; run it after
  changing shared code. `#if os(macOS)` is fine for small platform facts (`MozillaAccount.deviceName`).
  Desktop code still moves here in waves as the iPhone app needs it. When a file needs one app's types,
  split it (`DataFile` + desktop's `DataFile+Reporting`); only a call shared code itself must make into the
  app goes in the contract, as a small enum each app defines (`DataFileNotices`, `HistoryHost`).
- Root `Makefile` delegates `gen`, `build`, `test`, `run`, `release`, `install`, `size`, `icon`, and `clean` to `desktop/Makefile`, and provides `web` / `website-assets` for `website/` and `shared-check` for `shared/`.

## iPhone / iPad app (`mobile/`)

- **Never use the iOS Simulator locally** (or the device tools that boot one): this Mac can't handle it. `make mobile-build`
  builds on this Mac as a "Designed for iPad" app. **Don't run `make mobile-test` locally on routine commits** — it
  launches an iPad window on screen; GitHub CI (`.github/workflows/mobile.yml`) runs `TuffTests` on the iOS Simulator
  on every push and pull request instead. Only run a targeted test locally if actively debugging a test or asked.
  `make mobile-device DEVICE="<name from xcrun devicectl list devices>"` installs a Debug build on a
  phone or iPad: always on the user's iPhone once a mobile change is done, on the iPad only when asked. Signing: team QPRA5J4957, automatic (`-allowProvisioningUpdates`).
- `make mobile-archive` makes the signed Release build for App Store Connect; `make mobile-testflight` also uploads it, only when the user asks. Both need
  Xcode signed in to the Apple account. A new use of an API Apple wants a reason for (file dates, `UserDefaults`, disk space, uptime) goes in `PrivacyInfo.xcprivacy`.
- The app is the target `Tuff` in `mobile/project.yml` (XcodeGen), compiling `mobile/Tuff`, `shared/TuffKit` and
  `shared/Resources`. Its side of the host contract is `Tuff/App/Host.swift` and the `*Host.swift` files. Builds run on this Mac have
  the ID suffix `.mac` (`TUFF_ID_SUFFIX`) and no entitlements; tests keep their data in a temporary folder.
- **Extensions:** `AutoFill/` (passwords in other apps), `Widgets/` (also the Control Center / Action button controls), `Action/` ("Open in
  Tuff" in the share sheet). `Outside/` is compiled into all that ask Tuff for something: an `Arrival` comes as a link in Tuff's own scheme
  (`TUFF_SCHEME`) or from an App Intent, and `Browser.receive` does it. Any website can send such a link, so nothing
  that listens or changes things may be one. AutoFill reads a copy of the sealed passwords in the App Group (`SharedVault`, written by
  `AutoFillCopy`); its target lists the shared files it leaves out, so a new file in `shared/TuffKit/Passwords` may need adding there.
- `Browser` (`Model/Browser.swift`) holds the tabs, the selection and which sheet is open; `WebTab` owns a
  `WKWebView`, made the first time the tab shows (restored tabs bring back their back / forward list from
  `SessionHistory`). The page runs under the bottom bar: `WebContainer` sets `obscuredContentInsets` and the
  minimum / maximum viewport insets. Public WebKit API only: external TestFlight review rejects private SPI.
- **Page zoom** (`Web/PageZoom.swift`) is a viewport tag of Tuff's own, never `WKWebView.pageZoom`: on iOS that widens the layout by the zoom, so the page runs off the side.
- **The bottom bar slides as one piece, of the same glass as the panel** (`PanelGlass`; `isCovered` hides it while the panel is up) (`UI/BottomBar.swift`, UIKit too): `WebTab.scrolled` hands it the finger's movement
  (`follow`), and it glides the rest of the way when the finger lifts (`release`) or swipes faster than the glide itself. `Browser.barCollapsed` is only true tucked away.
  Where its + rests comes from `BottomBarController.plusFrame`, not SwiftUI's global frame, which moves with the bar.
- **The tab view** (`UI/TabSwitcher.swift`, UIKit animations again) is a row of overlapping cards, by last use, the
  latest on the right. It opens on the tab before the showing one: the page shrinks away (a `snapshotView` of it) and the cards
  fly out of the tabs button, so `TabSwitcherController.picture` must match how `TabsButton` draws them. It keeps its own copy
  of the bar's glass and buttons, handed over to the real ones once a picked card has landed. `Browser.showTabs` / `hideTabs`.
  Pages' pictures are kept on disk (`Model/TabPictures.swift`), taken when a page loads, is left or the app is; only those of recent
  tabs and cards near the front stay in memory (~10 MB each).
- **Spaces** (`Model/Spaces.swift`): a space has `items` (pinned tabs, in folders that nest) and is on a `Profile`, which has the
  favourites and a data store of its own. An open pinned tab's `WebTab.savedID` is its `SavedSite`'s ID. In the tab view
  swiping up opens the shelf (`UI/TabShelf.swift`), which is the wide layout's sidebar (`SpacePager`): favourites, the space's name, pinned tabs, open tabs.
- **An iPhone's tabs are its own** (`Browser.hasOwnTabs`, by the device, not the window's width; an iPad's are in the spaces, as the Mac's):
  they're in no space (`WebTab.spaceID` is `Browser.ownID`), never sync, and are the only cards in the tab view. The spaces, with the tabs other devices
  have open in them, are in the shelf; a page of theirs can be the showing one without being a card. `shownID` is where new tabs go, `sidebarID` the space
  the sidebar is on. What a space's page opens is the phone's own, on that page's profile (`ownProfileID`). "Same Open Tabs" is on from the start there.
  Its pins are its own too (`Browser.ownPins`, `SavedPlace.own`, kept in `spaces.json`): tiles under the cards (`OwnPinsRow`), never synced, never cards, and
  not mixed with the spaces' pinned tabs or favourites. Pinning one of the phone's tabs pins it there; "Keep in <space>" in the page menu sends it to a space.
- Incognito is one more space at the end of the row, on a store kept in memory. Idle tabs go to `Model/TabArchive.swift`.
  Pinned rows and folders (`UI/PinnedRows.swift`) are the same in the shelf and the sidebar. `FolderIcon` is a copy of the desktop's (shared code holds no
  views); folders' colours and icons are `FolderLook`, and sync in `tuffColor`, which only a device that knew the colour may empty.
  `spaces.json` is on users' phones: new fields are optional or decoded by hand.
- **Wide windows** (`Browser.isWide`, by the window's size, set in `RootController`) show `UI/Wide/` in place of the bottom bar, panel and tab view:
  sidebar or tab strip, command bar, page menu as a popover. The sidebar follows the desktop's: favourites, then `SpacePager` (a page per space, name
  on top; a swipe changes space as the finger lifts, `SpacePager.Swipe`), then `SpaceIcons`. Hidden, the page fills the window (`Browser.pageFillsWindow`)
  under one button. The card's corner radius is the system's (`CornerProbe`); only a real iPad shows the right one. Split view: `Model/Splits.swift`, drawn by `PagePanes`, whose panes are keyed by
  tab, or a pane on its way out takes the web view from the one it moved to. Keyboard shortcuts and the iPad's menu bar are `App/Commands.swift`.
- **Passwords, addresses, cards in pages:** `Passwords/PagePasswords.swift` and `PageForms.swift` answer the shared page scripts, and the
  suggestions show over the keyboard (`FillBar`). Only for a field the user has just touched (`PageWebView.lastTouch`). `OwnerCheck` asks for Face ID,
  for a card every time (`always`). The shared code's rules for cards (Passwords and translation, below) hold here too.
- **Picture in picture** (`Web/PictureInPicture.swift`; the page script is shared, `shared/TuffKit/Web/PictureInPictureScript.swift`): from the page menu, and by
  itself when a tab with a video playing is left. While its video floats the web view stays in the window behind everything (`stayBehind`): off it, WebKit
  takes the page for hidden and pauses it. A tab whose video floats isn't archived.
  WebKit won't float a video in a page as the app is left, and iOS cancels one asked for less than ~0.1 s before the app stops being active (measured on an
  iPhone 17 Pro), so `TuffApplication` (`App/Application.swift`) asks as a finger starts up from the bottom edge; `sceneWillResignActive` is too late.
- **Browser extensions** (`Tuff/Extensions`, `ExtensionManager`; from the Chrome Web Store, Firefox Add-ons, Edge Add-ons or a file): public
  `WKWebExtension*` API only. The shim (`ExtensionCompat`), packages, permission texts and most of Tuff's own answers are shared with the desktop
  (`shared/TuffKit/Extensions`): `ExtensionAPISupport.performShared` first, then each app's `ExtensionAPIBridge.perform`.
  - iOS runs service workers only for apps with the default-browser entitlement, so a worker runs as a background page
    (`ExtensionCompat.runWorkerInPage`; `workerPageScript` has what a worker finds in its scope and a page doesn't). It can't answer its pages' requests.
  - Extensions' pages say they're in Chrome, a Firefox add-on's in Firefox (`firefoxPageScript`). As Safari, Bitwarden waits on a Mac app in an endless loop.
  - The `ExtensionManager` window is the only one: `windows.create` opens tabs (the shim). A popup is a sheet, zoomed to its width (`fitPopup`); side panels are
    `ExtensionSidePanel`; menu items are kept by Tuff (`ExtensionMenus`, `extension-menus.json`), as iOS leaves them out of pages' menus; commands are in `App/Commands.swift`.
  - Requests can't be blocked or changed by an extension's code (`webRequestBlocking`), only by `declarativeNetRequest`; the install card says so.
    Rules that send a page elsewhere by an expression WebKit refuses are Tuff's (`ExtensionPageRedirects`, `extension-redirects.json`; desktop too).
    So are a session's block / allow rules with a `regexFilter` that WebKit refuses (`a|b`) or misapplies: it ignores `tabIds`, `excludedTabIds` and, beside a
    `regexFilter`, `requestDomains` (`ExtensionTabRules`: content rule lists for just those tabs). Claude checks that its own are in before every click:
    `getSessionRules` has to give just the `ruleIds` asked for, which WebKit ignores too.
  - Settings extensions may change, and their proxy, are in `Extensions/ExtensionSettings.swift` (`extension-settings.json`). Proxy scripts and Firefox's
    `proxy.onRequest` go through a relay on 127.0.0.1 (`ExtensionProxyRelay`, shared), whose port iOS takes away in the background (`checkListening`).
    Only web pages use the proxy: Tuff's own requests (icons, resumed downloads) don't.
  - `chrome.debugger` (extensions that use the browser for you: Claude, Nanobrowser, anything on Puppeteer) is Tuff's own, unlike desktop's, which uses
    private WebKit: `ExtensionDebugger` answers the DevTools commands, mostly through a script it puts in the page (`DebuggerPage`, `window.__tuffCDP`).
    Clicks and keys are made-up events (`isTrusted` is false) whose default actions the script does; `Network` / `Fetch` see only the page's own `fetch` / XHR and
    documents; "isolated worlds" are the page's. No choosing files, other device sizes or extra headers. A debugged tab off screen stays in the window behind
    everything (`stayInWindow`), or WebKit pauses it; it all stops when Tuff is left. `DebuggerBar` says who is using the page, with Stop.
  - Work the page does for an extension goes through `E.quietly` (a timer): focus given straight from an app's script calls up the keyboard, which moves the
    page. Pictures are of `ExtensionTab.pageArea`, not of the whole view, which goes on under the bars: extensions work out where to click from them.
    `pointerId` 1 is the made-up pointer, whose capture is Tuff's own (`lendCapture`).
  - A closed side panel goes on behind everything in the window (`ExtensionSidePanel.kept`, `goBehind`), unless `panelsKeepWorking` (Settings → Extensions) is off:
    agents run in their panel. A tab's own panel is a page of its own. Popups still end when closed, as WebKit has it.
  - Tab groups (`ExtensionTabGroups`) are extensions' own and last until Tuff quits: the user has no groups of open tabs here to match them to.
  - `webNavigation`'s events for pages changing their own address, and for tabs pages open, are worked out by `ExtensionNavigation`.
  - In Swift regexes over extensions' code use `.wordBoundaryKind(.simple)`: by default `\b` finds no boundary in `self.onfetch`.
  - A test that awaits a call which never answers hangs `make mobile-test`; so does evaluating JavaScript in an extension's page that spins.
- **Customization** (Settings → Appearance; `AppSettings.Values`): what can go on the bar, be a held button's second action or a page menu tile is `PageAction`
  (`Model/PageAction.swift`), most of it by way of `AppCommand`. The bar's buttons are placed by `BarRow` alone: the panel and the tab view draw copies of it, taps on the
  falling panel are worked out from its `margin` / `outerWidth`, and the cards fly from `tabsCentre`. Colours come from `Browser.chrome`, `surround`, `backdrop` and `barLook`, never
  `Space.surface` or `PanelGlass.surround` straight, or True Black and the tint strength miss them. The accent is the window's `tintColor` (`RootController.matchAccent`).
  Icons to choose from are `mobile/AppIcons`, drawn by `mobile/scripts/make-app-icons.py`; a new one also goes in `AppIcon` and `project.yml`.
- Settings' pages are `SettingsPage` values; `Browser.openSettings(to:)` opens one from anywhere.
- Downloads: `Tuff/Downloads`. `BackgroundDownloads` hands what `HTTPTransfer` hasn't fetched to a background `URLSession` when Tuff is left.
- Dialogs: `Prompt` / `PromptPresenter` like desktop's (`UI/Prompt.swift`), never `.alert`.
- **The search panel and the page menu are one panel** (`UI/BarPanel.swift`; `Browser.panel` says which it shows): the bar's +
  widens into the address bar of either, and tapping the menu's address turns it into the search, address selected, in the same tab.
  **It moves with UIKit animations, not SwiftUI's** (its contents are SwiftUI, in `SearchSheet.swift` and `PageMenu.swift`). SwiftUI works out each frame on the main thread, which missed 120 Hz, and calling the keyboard up
  blocks that thread. The panel rises by its own height on the tap; 55 ms later the keyboard's height is added, by the last
  height it had, not when it arrives (~90 ms on an iPhone 17 Pro): waiting for it made the panel stop half way and start again.

## Dialogs: always custom, never native

- **Do not use `NSAlert`, `.alert(...)`, `.confirmationDialog(...)` or other native macOS dialogs
  for anything a user will see.** They clash with the app's look. The only exception is niche
  debugging output that realistically only the developer will ever see.
- Every confirmation, warning or notice uses the app's own card: build a `Prompt` and show it
  with `PromptPresenter.present(_:)` (`TuffBrowser/Window/Prompt.swift`). It returns `true` when
  the user confirms. Set `host: .settings` when it is raised from the Settings window so the
  card covers that window instead of jumping to the browser window.
- Give the card an icon (`icon`, or an SF Symbol via `symbol` / `symbolColor`), a clear
  title, and a message that says what will happen. Use `destructive: true` for anything that
  deletes or can't be undone.
- **The main action always shows its keyboard shortcut** as a `KeyHint` chip inside the button:
  ⌘↩ for destructive actions (so a stray Return can't confirm them), ↩ otherwise, and Esc
  cancels. `Prompt` handles this automatically; any new dialog-like UI must do the same.
- The card also does text boxes (`fields`, with `secure` for passwords) and a checkbox
  (`checkbox`, e.g. "Don’t ask again"); use `PromptPresenter.ask(_:)` to get what was typed and
  ticked. `confirmKey` swaps the confirm shortcut when another key fits better (Quit uses ⌘Q).
  Page dialogs (`alert` / `confirm` / `prompt`, HTTP sign-in) and the quit confirmation all go
  through it.
- If an existing feature needs something the card can't do yet, extend `Prompt` / `PromptCard`
  rather than reaching for a native dialog.

## Performance: things that were measured, don't undo them casually

- **Keep the window opaque unless the Glass style is on** (`WindowSurface`). A see-through
  window more than doubles the GPU time of every frame a page draws (25% → 59% of an M1's GPU
  on a scrolling page). Vibrancy and Solid look identical in an opaque window.
- **No `.shadow` on a view that contains a web view or a blurred backdrop.** SwiftUI derives
  it from the live pixels every frame. Use `CardShadow` / `OutlineShadow` (a path shadow).
- **Web pages don't get user-installed fonts** (`WebEngine.makeConfiguration`). Granting each
  new web process access to them cost 46 ms of blocked main thread per tab / cross-site
  navigation here, and once hung for 5 s.
- **Don't turn on WebKit's process prewarming or web-process cache.** Both hand new pages a
  suspended process, and attaching to one blocked the main thread for 0.3–0.6 s in about half
  the tries measured.
- **Loading backdrop** (Settings → Animations, `Theme.loadingBackdrop`): until a new web view first draws
  (`_webView:renderingProgressDidChange:`, `Tab.awaitingFirstPaint`), `WebStackView` keeps it at alpha 0 over
  `Window/LoadingBackdropView.swift`. Never `isHidden`: WebKit doesn't draw a page it thinks is hidden, so it would
  never report painting. The logo animations are Core Animation layers, so a page loading on the main thread can't stall them.
- Rows and tiles get `selected` from their list, not by asking `state.selectedTab`; views that
  change many times a second (`LoadingSpinner`, `LinkPreview`) read their own state so their parents don't re-run.
- **Launching** (`App/Launch.swift`): AppKit loads the Writing Tools framework on the main thread to
  decide about an Edit menu item (260–380 ms between the two launch callbacks), so `main` starts loading
  it on another thread first. Letting the run loop turn between launch steps (so WebKit could get on
  with the first page meanwhile) was tried and taken out: the window came 0.4 s later and the page no
  sooner. `launchclock` in a debug script prints when each step happened.
- Measuring: `hitch start` / `hitch stop <label>`, `layers <path>`, `timeopen <url>`,
  `timeload <url>`, `loadstat <url>` (with the web process's CPU time and the page's own timings),
  `launchclock`, `blockerscripts`, `snapscreen <path>` in `TUFF_DEBUG_SCRIPT` (see
  `Support/PerfProbe.swift`). Page benchmarks need the screen unlocked: a locked Mac reports every
  page as hidden. Compare medians of several runs taken while the Mac is otherwise idle: with other
  work going on, wall-clock numbers double (run the two things being compared turn about, and trust
  the web process's CPU time over the clock).
- Those commands only exist in Debug builds, which are unoptimised. For numbers that mean something,
  build Release with them compiled in, somewhere of its own:
  `xcodebuild … -configuration Release -derivedDataPath <dir> SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG
  PRODUCT_BUNDLE_IDENTIFIER=ca.beckettclarke.TuffBrowser.debug CODE_SIGN_IDENTITY=-`, and always give it
  a `TUFF_DATA_DIR`. A real Release build ignores `TUFF_DATA_DIR` and opens the real profile.
- **PDF annotations:** PDFKit draws each one (notes, marks, signatures) in a layer of its own at 1 pixel
  per point, magnified without smoothing, so notes looked doubled on a Retina screen. `TuffPDFView.sharpenAnnotations`
  raises those layers' `contentsScale` to the zoom's, after a zoom, a page showing or an edit (never per frame).
  `snap` doesn't show the difference (it redraws the page): `pdf layerscale` in a debug script lists the layers' scale.

## Page cost: what Tuff adds to every page

Every frame of every page pays for what Tuff injects, on top of what WebKit costs in Safari.

- Tuff's own page scripts share one content
  world (`WebEngine.scriptWorld`; each extra world is a whole JS global per frame). A script for one or
  two sites gets URL patterns (`ExtensionContentScripts.makeScript`), not a check inside it. No
  document-wide MutationObserver in pages (`LiveFavicon` watches only `<head>`).
- **Content blocker, generic hiding:** hiding by a class, an id or the site a link goes to (12,800 of the
  lists' ~13,500 generic selectors, and those with per-site exceptions) is applied by a script where a
  document uses them (`shared/TuffKit/Web/GenericHiding.swift`, a table of hashes searched in place), not by a rule
  list. As one style sheet WebKit indexed every selector again for each document: 13–17 ms in every
  frame of every page, and a page with 24 frames loaded in 550 ms instead of 220 (bare WebKit: 160).
  The script uses no MutationObserver: it looks before each frame while the document loads, then when
  the page changes size or element count, and every 4–16 s. What it can't look up stays in a list of
  its own with no trigger conditions, so WebKit compiles it once per process into one shared style
  sheet (`$generichide` is an `ignore-previous-rules` after it). Generic selectors that test `[style]`
  above the subject are left out: one on a page makes every `element.style.x = …` sync the attribute
  and run invalidation.
- **Content blocker, uBO Lite scriptlets:** a tab only carries the bundles its site (or a frame's site)
  has entries in, decided at navigation (`AdvancedContentBlocker.prepare` / `prepareFrame`, from the
  host index kept beside the scripts); elsewhere the page world gets `everywhere.js` (what uBO gives
  every site) and nothing else. Each ruleset sits behind `__tuffScriptletNeeds`, which asks uBO's own
  question of a hash table instead of decoding its tables in every frame. Every new web process parsed
  all three bundles (+14 ms before the first paint; now +3). Checking a change to the guard: run the
  bundle with the guard and with it forced true over a few thousand hosts and compare the calls made.
  The scripts keep their big data arrays as `JSON.parse` strings (`compactingDataLiterals`).
- **The user's own rules** (`shared/TuffKit/Web/UserFilters.swift`, Settings → Privacy → My filter rules) are a rule list
  of their own, but their `@@` / `#@#` lines also go into every other list: an `ignore-previous-rules`
  only reaches rules in its own list, so an exception left only in the user's list undoes nothing built in.
- **Site-bound hiding rules fire on document loads only** (`"resource-type": ["document"]`,
  `FilterListParser.domainTrigger`). As `url-filter: .*` rules on every load, each image / script /
  fetch ran through all ~11,000 of them: Speedometer NewsSite 3.5× slower, on a site none were for.
- **Nothing in Tuff's page scripts runs on every click, key press or scroll** unless the page needs it.
  `PasswordAutofill` adds those listeners only after a sign-in field shows up; searching the document on
  each click made Speedometer's TodoMVC delete / add steps 2–4× slower.
- **The sidebar's media card asks the page, the page never reports** (`Sidebar/MediaMiniPlayer.swift`): while a
  background tab has media, it runs one small script in the page once a second (every 3 s paused). The only
  thing in every page is `Web/MediaSessionHook.swift`, main frames only, which wraps `MediaSession`'s setters
  to remember what the page gave them (pages can't read their position back), and `HTMLMediaElement.play` to
  keep weak references to the last few players (Spotify's isn't in the document). It adds no listeners.
  Its Glass option (Settings → Mods → Media Player, off by default) floats it over the tab list with a
  within-window blur, which redraws while the list scrolls under it; its shadow is `CardShadow(hollow:)`.
- **Pages never get other sites' notification decisions** (`WebNotifications`): each frame asks for its
  own once, with a `prompt()` Tuff answers silently, and is told to ask again when the user changes one.
  A table of every origin baked into the page script saved that one round trip but handed pages a slice
  of the user's history.
- `desktop/scripts/perf/` has the harness: `bare.swift` (the bare `WKWebView` host, which takes rule
  lists and user scripts one at a time), `tuff.py` (runs a build with a debug script and timestamps
  its log), `loadstat.py` / `launchab.py` / `uibench.sh` (page loads, launch, UI frame hitches), and
  `scriptlet-guard-check.js`. `withservers.sh` serves the test pages around a command.
- Measuring page cost without the app: a bare `WKWebView` host running
  `browserbench.org/Speedometer3.1/?startAutomatically&suites=…` and reading `benchmarkClient._metrics`,
  with Tuff's rule lists / scripts added one at a time. It needs
  `ProcessInfo.beginActivity(.userInitiated, .latencyCritical)`, or App Nap halves every score.

## Build and test

- **Don't run `make test` or `make mobile-test` locally on every commit.** Both launch `Tuff.app` and pop up windows on
  the user's screen. Locally, verify changes compile with `make build`, `make mobile-build`, and `make shared-check`
  (none of which open windows). GitHub Actions runs the full Mac, mobile, and shared checks automatically on push to
  `main` and on pull requests (`.github/workflows/mac.yml`, `mobile.yml`, `shared.yml`). Only run tests locally
  (preferably scoped with `-only-testing:...`) when actively debugging a failing test or when the user asks.
- `make build` regenerates `desktop/TuffBrowser.xcodeproj` from `desktop/project.yml` (XcodeGen) and builds Debug. `make build`,
  `make test` and `make release` run xcodebuild through `desktop/scripts/xcbuild.py`: a progress bar (Swift files
  compiled, ETA from the last full run, kept in `build/.xcbuild-history.json`), warnings and errors at the
  end, the total time, and the full output in `build/<label>.log`. It exits with xcodebuild's status, so a
  failed build stops `make run`.
- `make run` builds and launches.
- `make install` builds Release and copies it to `/Applications` (~3.5 min: whole-module optimisation
  recompiles every file, plus a dSYM). `make install-fast` does the same but compiles only what changed
  and skips the dSYM, in its own derived data (`build/FastRelease`). Releases (`release.sh`) don't use it.
- `make web` serves `website/` locally at `http://127.0.0.1:4173`.
- The link preview image (`og:image` / `twitter:image` on every page, `website/assets/social-card.jpg`, 2400×1260) is drawn by
  `branding/social-card.html`; `make social-card` renders it again with headless Chrome after the screenshot or tagline changes.
- `make test` runs the unit tests (`TuffBrowserTests`). Under XCTest the host app opens no window and
  loads no profile (`App/main.swift`), so tests must not rely on `AppDelegate.shared`. A test that can only
  run by waiting on a long timer skips itself unless `TUFF_SLOW_TESTS` is set (the one such test waits 35 s
  for an extension's background worker to go idle). `make test-full` sets it, as `TEST_RUNNER_TUFF_SLOW_TESTS=1`:
  xcodebuild passes the test host only variables named that way. A test that puts a window on
  screen (showing a `Prompt` does) closes it before it ends, or it stays `NSApp.keyWindow` for later tests.
- Debug builds can be scripted with `TUFF_DEBUG_SCRIPT` (see `desktop/TuffBrowser/Support/DebugHooks.swift`),
  e.g. `snap` / `snapall` for screenshots and `prompt yes|no` to answer an on-screen card. Such a run stays out of sight and never takes the
  focus (`TestCopy.isUnseenRun`), so it doesn't pull the user to another desktop. `TUFF_DEBUG_SHOW=1` shows it: only for what needs a window
  really in front (`scripts/perf` and `readme/shoot.sh` set it), and tell the user first.

## Updates

- Flint (`desktop/Vendor/Flint`, copied in from its own project) installs GitHub Releases of
  `beckettclarke/TuffBrowser` (`Updater.app` in `App/AppDelegate.swift`). Channels: stable and nightly.
  It checks only in Release builds; Debug has its own bundle ID. Settings → About has the controls.
- Ship with `PUBLISH=1 desktop/scripts/release.sh`. The tag is `v` + `MARKETING_VERSION` and the asset is
  `Tuff-<version>.zip`. The installer `Tuff.dmg` is made by `desktop/scripts/make-dmg.sh` (Finder lays the window out;
  the background is `branding/dmg/background{,@2x}.png` if present, else `desktop/scripts/make-dmg-background.swift`).
  Nightlies use `MARKETING_VERSION=0.2.0-nightly.<yyyymmdd>`, counted against the
  next version.
- Signing: `desktop/scripts/release.sh` finds a "Developer ID Application" certificate in the keychain and, if
  a `tuff-notary` notarytool profile exists, notarizes + staples the app and DMG, with no variables needed.
  Without the certificate it warns and signs ad hoc. **Before publishing, check the output says "Signing as:
  Developer ID…" and not WARNING**; if it warns, tell the user what's missing (setup is in the script header:
  the certificate and `notarytool store-credentials tuff-notary` need the user's Apple account) rather than shipping ad hoc.
- Flint reads releases without authentication, so the repo must be public for updates to be found.

## Changelogs

Use concise sentences that users can understand. Focus on the visible improvement, not implementation details.

Examples:
- Redesigned app icon
- New space selector dropdown in horizontal tabs mode
- Added onboarding screen
- Revamped adblocker

## Right-click menu

- Pages get Tuff's own card (`Window/PageContextMenu.swift`) unless Settings → General → "Native
  right-click menu" is on (off by default). `TuffWebView.proposedMenu`, from WebKit's private
  `_webView:getContextMenuFromProposedMenu:…` (in `Tab+Web`), takes WebKit's items and returns nil, so
  no native menu opens (even an empty one cost 100–200 ms). The items keep WebKit's actions, which
  still work afterwards. Tuff's changes to the menu (`addTuffItems`) serve both paths.
- Back / Forward / Reload and Cut / Copy / Paste show as a row of icons; "Download Image" is a split
  row (click: as is; submenu: other formats, converted in `Downloads/ImageConversion.swift`, which has
  its own lossless WebP encoder because ImageIO can't write WebP).
- Debug script: `rightmenu native|tuff|list|pick <title>|open <title>|key <code>|downloads <folder>`.

## Keyboard shortcuts

- The menu bar is the source of truth (`App/MainMenu.swift`); the user's changes (Settings → Shortcuts,
  `AppSettings.shortcuts`, keyed by selector + tag) are put on the items by `App/MenuShortcuts.swift`.
  Never write a shortcut into a tooltip, hint or sentence as text: use `MenuShortcuts.help(title, #selector…)`
  / `keys(…)` / `numberedText(…)`, so it shows the user's shortcut (or none). Shortcuts a focused page may
  not take are commands in `MenuShortcuts.reservedIDs`, not keys.

## Bookmarks

- `shared/TuffKit/Model/Bookmarks.swift`: `BookmarkStore` keeps each profile's bookmarks (folders nest) in
  `bookmarks.json`; Incognito windows use the main window's. The `BrowserState` extension (`Model/Bookmarks+Browser.swift`) has
  the actions (⇧⌘D bookmark / edit, open, edit, delete), all through `Prompt`.
- "Same bookmarks in every profile" (Settings → Spaces & Profiles, `BookmarkStore.setShared`) keeps one
  list under `BookmarkStore.sharedKey` in place of the profiles'; the file decides the mode, so there's
  no separate setting. Callers still pass their profile and the store maps it. Turning it on merges every
  profile's (main window's profile first, kept as it was); turning it off gives each profile a copy.
- The bar (`Window/BookmarksBar.swift`) and the address bar's star exist only in the horizontal
  layout (`settings.tabs.showBookmarksBar`, ⇧⌘B, off by default). The vertical layout shows no
  bookmarks UI: the Bookmarks menu (`App/BookmarksMenu.swift`) and command bar results find them.
- `tuff://bookmarks` (Bookmarks → Show All Bookmarks, ⌥⌘B) is an HTML page like History, for both layouts:
  `Web/BookmarksPage.swift` holds the page and answers its `bm.*` messages (folder tree, search, drag to
  reorder or move, edit / delete with undo, import / export). It redraws when `BookmarkStore.didChange` fires.
  Bookmarklets are opened by the app, never run inside the privileged page.

## Passwords and translation

- Passwords (`Passwords/`; the store and page scripts are in `shared/TuffKit/Passwords`): `PasswordStore` keeps saved logins globally (shared across all profiles) AES-GCM encrypted in
  `passwords.sealed`, key in `passwords.key`. Deliberately not the keychain: Tuff is signed ad hoc, so
  the keychain treats every update as a new app and asks for the login password. The same reason
  `Web/WebCryptoKey.swift` hands WebKit its WebCrypto key from a file. `PasswordAutofill` runs in Tuff's
  content world (`WebEngine.scriptWorld`, out of the page's reach); trust the frame's `securityOrigin`, never what the page posts.
  Which logins count as the same site comes from the Public Suffix List (`shared/TuffKit/Support/PublicSuffix.swift`,
  `scripts/update-public-suffixes.sh`), never `URL.hostParts`, which is for display only.
- Addresses and cards (`shared/TuffKit/Passwords/Autofill*.swift`, desktop's `ContactAutofill`, `CardAutofill`) are sealed in `autofill.sealed`
  / `autofill.key` like passwords; both kinds of field share one page script. Cards: https frames only (from
  `securityOrigin`), Touch ID before every fill, never the security code, and never a number in a log (`SavedCard`
  prints itself masked). A field the user can't see is never filled (`looksVisible` in the script).
- Translate (`shared/TuffKit/Web/PageTranslation.swift`; desktop's `PageTranslation+Tab`, mobile's `Web/Translation.swift`): Apple's Translation framework through `.translationTask`
  (`TranslationHost` in `WebCard`), or Google's keyless endpoint when the user picks it. Never send a
  page to Google without the user's choice (Settings or the card); Incognito always asks.

## Import

- `Model/BrowserImport.swift` (sources, history, bookmarks, spaces) + `BrowserImportSecrets.swift` (passwords, cookies,
  addresses, cards, exported files) + `ImportCrypto.swift` (decryption). Settings → Import and the welcome screen share
  `BrowserImporter.run`. Debug: `import <browser id> [kinds]`, `import file <path>`.
- Several profiles at once (`BrowserImporter.run(_:profiles:of:…)`, `ImportProfilePicker`): each goes into the Tuff profile with its name, made if
  there is none, with a space of its own; one alone goes into the chosen profile. `destinationNames` takes all of the browser's profiles, so
  a name shared by two is numbered the same way every time. `ChromiumKeyCache` keeps macOS to one Keychain question. Debug: `import all <browser id> [kinds]`.
- Chromium browsers: passwords, cookies and cards are AES-128-CBC under a key from their "<Name> Safe Storage" Keychain
  item (`BrowserSource.keychainServices`, else found by name). Reading it makes macOS ask for the login password, once per
  import; Deny is reported, never retried silently. Cookie values from DB version 24 start with the host's SHA-256.
- Firefox family: `logins.json` decrypted with `key4.db` (PBES2/AES or old SHA-1/3DES; logins 3DES or AES-256). A Primary
  Password is asked for on a `Prompt`. Firefox's cards are locked to Firefox (OS keystore) and aren't imported.
- Safari: history / bookmarks / `Cookies.binarycookies` need Full Disk Access; its passwords and cards only leave through
  File → Export Browsing Data (a ZIP, read by `readExport`, which also takes CSV / HTML / JSON).
- Open tabs (Chromium, `Model/ChromiumSessions.swift`): the newest `Sessions/Session_*` (SNSS: UInt16 size, UInt8 id,
  struct or `base::Pickle` contents) is replayed like Chromium's restore. Tab groups become folders (colours map by
  number to `Folder.colorOptions`), pinned tabs stay pinned, the rest join `currentSpace.tabs`; pages already open are skipped.
- `BrowserImportTests` builds each browser's files and reads them back; CommonCrypto doesn't check PKCS#7 padding, so
  `ImportCrypto.decryptCBC` does.

## Sync

- Two stores, either or both at once, each with its own `SyncManager` (`.shared` is Mozilla's, `.icloud`) and state file;
  the rest of the app asks `Sync`, which joins them. The records and merging are the same; only the `SyncServer` differs.
- **Both on:** what one store brings in, the other sees as a local change and passes on. Two rules keep that from doubling
  or undoing things: a new item's ID comes from the other store's map or `SyncIDs`, never straight from `SyncGUID.make()`,
  and a change the other store just applied waits longer (`relayedChanges`), so its own device uploads it first.
- **iCloud** (`shared/TuffKit/Sync/CloudStorage.swift` over `CloudKitDatabase.swift`; container `iCloud.ca.beckettclarke.TuffBrowser`,
  private database, a zone per collection, one record type `Item`: `payload` encrypted, `ttl`). CloudKit gives out change tokens, not
  times: `CloudStorage` makes up times and remembers their tokens (`Cursor`); a lost one only means reading everything again.
  One request covers every collection; silent pushes bring other devices' changes (never to the Mac that made them, so two copies
  on one Mac can't test it). Passwords have a key of their own in iCloud Keychain (`CloudPasswordsKey`): without it they
  wait and the rest syncs. A missing `meta` record after a first sync means the user deleted the data: sync turns off, it never re-uploads.
- iCloud records say icons and colours exactly (`SidebarSync.Options.exact`), beside Zen's approximations, which don't round-trip.
- **The iCloud entitlements are added after the build** by `desktop/scripts/icloud-sign.sh` (from `make release` / `install` and
  `release.sh`), with a Developer ID profile that `make -C desktop icloud-setup` makes. Never put them in `project.yml`: without a
  profile macOS kills the app at launch. A build without them hides iCloud (`TuffCloud.isAvailable`); web apps never have it.
  Developer ID builds use CloudKit's Production: a new record field has to be saved once from a Development build
  (`make build ICLOUD=1`), then deployed in the CloudKit Console. Debug: `sync icloud|icloudoff|iclouddelete`.
- The engine is in `shared/TuffKit/Sync` (`SyncManager`, `SidebarSync`); what each app adds is `SyncHost` and `SyncSidebar`
  (desktop `Sync/SyncHost.swift` + `SyncSpaces+Browser.swift`, mobile `Sync/SyncHost.swift`), per `shared/HostContract.swift`.
- The iPhone app's entitlements (`mobile/project.yml`) say Production even in Debug builds, or it wouldn't see what an installed
  Tuff on the Mac writes. `TUFF_ICLOUD=NO` (builds run on this Mac) leaves them out and hides iCloud. While open tabs sync, idle
  tabs in the spaces aren't archived (an iPhone's own still are): that would close them on the Mac.
- Firefox Sync with a Mozilla account: Tuff syncs with Firefox, Zen and other Tuffs
  (bookmarks, history, passwords, open tabs, Zen's spaces, Send Tab; not extensions). Settings → Sync (`SyncSettings.swift`).
- Sign-in is Mozilla's own page in a tab, as the Firefox for iOS OAuth client (Mozilla registers no
  clients for other browsers): `Tab+Web` hands the redirect to `SyncManager.handleRedirect`, and the
  sync key arrives as a JWE for a one-off key pair (`ScopedKeysRequest`). Account and sync state are
  AES-GCM sealed in `Sync/` (`SealedFolder`), not the keychain, for the same reason as passwords.
- Bookmarks are a three-way merge (`BookmarkMerge`, tested in `SyncTests`): Firefox's toolbar is the
  bar, its Menu / Other / Mobile folders are folders at the end of the bar (as the Firefox import makes
  them), separators show as separators (one in the base with no ID mapping was never shown, so isn't
  taken as deleted), and queries are kept on the server untouched. Other kinds keep the server's last
  record and upload only changes. Unknown record fields are always preserved.
- Spaces (`SyncSpaces.swift`, tested in `SidebarSyncTests`) is Zen's sidebar sync, the "spaces" collection
  (Zen's `src/zen/sync/ZenSpacesSync*.sys.mjs`): space / folder / tab / container / split / layout records.
  Zen workspaces are spaces, Essentials are favourites, containers are profiles by name (the synced profile
  has none). Like Zen, incoming changes win; local changes are found by diffing Tuff's projected records
  against their digests from the last sync (`Memory.local`), so lossy fields don't bounce back. Splits,
  live folders, another device's `file:` tabs and unpinned tabs (unless "Include open tabs") are passed along untouched. Never runs
  before the session is restored (an empty sidebar would delete everything).
- Send Tab (`SendTab.swift`): the open-uri device command, Web Push encrypted (RFC 8291, tested against its
  example). Tuff polls `/account/device/commands` every two minutes; "Send to Device" is in the tab menu.
- Chrome sync isn't possible: Google only lets Chrome use it. The page points to Import instead.
- Testing without an account: `scripts/fake-sync-server.py 8765`, then a debug build with
  `TUFF_SYNC_SERVER=http://127.0.0.1:8765` and `sync fake; sync now; sync dump` in `TUFF_DEBUG_SCRIPT`
  (`sync sidebar` prints the spaces). `POST /debug/init` then `/debug/put/spaces` seeds it like a Zen account.
  Send Tab needs a real account.

## Data files

- Read Tuff's own JSON files with `DataFile.load` / `loadList` (`shared/TuffKit/Support/DataFile.swift`), never
  `try? decode … ?? []`: a missing file is empty, a damaged one is set aside as `<name>-unreadable-<date>`
  before the next save can overwrite it, and lists lose only their bad entries. For data that syncs, call
  `DataFile.reportDamage` so that kind's next sync merges afresh instead of uploading the gap as deletions.

## Downloads and torrents

- `tuff://downloads` (⌥⌘L) is an HTML page like History: `Downloads/DownloadsPageTemplate.swift`
  draws it from `dl.state` once a second; `Downloads/DownloadsPage.swift` (`DownloadsWebPage`) answers
  its `dl.*` messages. Confirmations there use `Prompt`, file pickers use NSOpenPanel / NSSavePanel.
- Web downloads: WebKit starts them; big GETs from servers that take ranges are handed to
  `HTTPTransfer` (several connections, dynamic range splitting, pause/resume across relaunches) in
  `DownloadManager.takeOver` (`Downloads/TurboDownloads.swift`). Partial files end in `.tuffpart`.
- **Links to files on a page that asks before it is left** (`beforeunload`; `Web/LeaveCheck.swift`): WebKit asks before the server has answered, and going
  on stops everything the page is fetching, even if a file comes back. So the page is told to stay and the request is made as a download: a file is
  that download, anything else shows the card and loads if the user leaves. Plain GETs only: a form isn't sent twice.
- Torrents: `Downloads/Engine/` is a self-contained BitTorrent client (Foundation, Network and
  CryptoKit only): v1/v2/hybrid, µTP + TCP, MSE, DHT (v4/v6), PEX, LSD, UPnP/NAT-PMP/PCP, web seeds.
  Everything runs on `engineQueue`; disk work on `DiskIO`. Seeding is off by default
  (`TorrentSettings.seedAfterDownload`). `TorrentBridge` ties it to the app (launch, magnets,
  .torrent files, the add sheet).
- The engine builds on its own for quick experiments, without the app:
  `swiftc -O -swift-version 5 -target arm64-apple-macos15.4 TuffBrowser/Downloads/Engine/*.swift ../shared/TuffKit/Downloads/HTTPTransfer.swift main.swift`.
  `TorrentTests` covers encoding, v2 merkle checks, the creator, MSE and the IP filter.

## Video page

- `Video/`: a video opened on its own (a file, or a link that answers `video/*` or an HLS playlist) gets Tuff's page (`VideoPage`: controls over the
  picture, the filmstrip with frame steps and clips behind a button or E). `Tab+Video` commits it at the video's own address, as `Tab+Markdown` does.
- **Back / Forward** to one: committing a page then adds a history entry and loses Forward. So the load is left to fail and `refillVideo` gives WebKit the page
  as it would an error page (`_loadAlternateHTMLString:…`), which keeps the entry.
- WebKit won't let a page standing in for a file read that file, so local videos play from `tuff-media://<token>/` (`VideoStream`, byte ranges, only to the
  tab that has the token). Videos on websites play from their own address.
- **MKV, WebM and FLV:** macOS decodes what's in most of them but can't open the files (WebKit reads a whole WebM into memory: 1.1 GB for a 1.1 GB file).
  `MatroskaReader` / `FLVReader` find the frames (`MediaIndex`) and `MP4Writer.header` makes an MP4 header pointing into the file's own bytes, which `VideoStream`
  serves in front of the file: nothing is converted or copied. VP8, and VP9 / AV1 with Vorbis, stay WebM in WebKit's own player. AVI, WMV, MPG and OGV have no
  decoder on macOS: the page says so and offers another app.
- **The readers take numbers from files anyone can send, and an overflow stops the whole app.** Limit each as it's read, use `MediaIndex.scaled` for times
  (a file may count in nanoseconds), and fuzz a change: `VideoTests.testDamagedFiles` is a small start.
- Clips (`VideoClip`) copy frames, starting exactly where asked by an edit list; a VP8 one starts at the key frame before. A link AVFoundation can't reach
  (plain http) is downloaded by WebKit first.
- Window snapshots (`snap`, `snapall`) show the picture black at times; the page has it. A web view in no window (unit tests) never loads a video.

## Email files

- An `.eml` file or a `message/rfc822` response opens in the viewer system Markdown, JSON and text share (`RenderedFileKind.mail` in `Web/Tab+Markdown.swift`):
  `Viewers/MailMessage.swift` reads it, `Viewers/MailRenderer.swift` draws it, `Web/Tab+Mail.swift` saves attachments. The first two also compile for Windows.
- **An email's HTML is never part of the page**, which has the address of the file or website it came from. It's written into a frame with no `allow-scripts`
  under a policy of its own, and web pictures wait for "Load pictures" (they tell the sender it was opened). The page's `tidy` is for looks: the frame has to
  hold without it, so never loosen the sandbox or the policy to make a message look right.
- The parser works on bytes (each part has its own character set), decodes parts only when asked, and limits depth, parts and headers. After a change run
  `MailTests` (`testDamagedFiles` is a small fuzz) and time it on something hostile: a string search repeated per part took 17 s once.
- WebKit calls no event listeners in a frame without scripts, so the page measures the message on timers (`watch`).
- An email on disk is read again when an attachment is saved, never kept mapped: a mapped file that gets shorter crashes the app.

## Web apps

- `WebApps/`: File → Install Page as App… (also the right-click card and command bar) makes the page an app
  with its own Dock icon, ⌘Tab entry and notifications. `WebAppInstaller.build` copies this Tuff's
  `Contents/MacOS`, `Frameworks` and resources (APFS clones) into `~/Applications/Tuff Apps[ (Debug)]/<Name>.app`
  with its own Info.plist (bundle ID `<Tuff's>.webapp.<id>`, `WebApp.icns`, no URL / document types, the
  config under `TuffWebApp`), removes quarantine and signs it ad hoc. Tuff makes its apps again when its
  build changes (`refreshAll`, 5 s after launch); running apps wait for the next launch.
- Run from there, the copy is in `WebAppMode`: `Paths.appSupport` is `<Tuff's folder>/Web Apps/<id>`, and
  WebKit's data is the app's own (macOS keeps it per bundle ID), as Safari's web apps' is. At launch it copies
  Tuff's `tuff.*` defaults and compiled ad-block lists; at install Tuff leaves the profile's cookies for the
  site in `seed-cookies.json`, so it starts signed in. No session, sync, torrents, onboarding or updater.
- Its window is `WebAppTitleBar` over a Seamless page, no sidebar. A link the user follows out of `scope`
  opens in Tuff; pop-ups and anything WebKit wants a new web view for open in Peek (`peekPopup`, keeping
  the opener for OAuth); `BrowserState.newTab` in an app never makes a tab. `navigator.setAppBadge` →
  Dock badge (`WebAppBadge`, only injected in apps).
- Passwords in an app are Tuff's, read-only (`Passwords/WebAppPasswords.swift`): the app reads Tuff's vault for
  its site and the profile it came from, and hands saves to Tuff through `Password Inbox/<app id>/`, one sealed
  file per change. An app must never write Tuff's `passwords.sealed` / `.key`.
- Web app data is deliberately not in backups. Testing: `webapp install|list|open|uninstall|mode` in
  `TUFF_DEBUG_SCRIPT`; run an app's `Contents/MacOS/Tuff` directly to give it a script.

## Session cookies

- `Web/SessionCookies.swift`: cookies with no expiry date (Schoology's sign-in, say) live only in WebKit's
  network process, so a quit signed you out. As in Chrome, with "Reopen tabs" on they are saved at quit
  (in the quit flow beside the "until quit" deletes) and once a minute, sealed in `session-cookies.sealed`,
  and put back in `BrowserState.restore` before the first tab wakes. The cookies reach the network process
  ahead of the page's requests, so the first load is already signed in (checked: no reload needed). Sites set
  to clear at quit are left out; Incognito keeps nothing.

## Speech recognition

- `Web/PageSpeech.swift` replaces `SpeechRecognition` / `webkitSpeechRecognition` in main frames of secure pages
  and in extension pages (TuffAgent's voice input): a page-world class that talks to the `tuffSpeech` handler, and
  `SpeechSession`, which feeds `SFSpeechRecognizer` (on-device when the language allows). Continuous mode splits
  phrases on a 1 s pause, each its own result, as Chrome does. Subframes keep WebKit's.
- Why: WebKit opens the microphone through the voice-processing unit. Its first start in a run took 0.9–1.4 s
  before audio (0.4–0.6 s now), turned all other audio down to 18%, put AirPods in call mode, and always used the
  Mac's default input. `Web/MicrophoneCapture.swift` is a plain AUHAL unit on the device chosen in Settings →
  Websites → Speech to text (`PrivacySettings.speechMicrophones`, `Support/Microphones.swift`): first connected wins.
  AVCaptureSession was measured at 2–6 s to start and AVAudioEngine can't follow a headset's rate change; don't swap.
- Debug: `speechmic [uid,system,…]` sets the order and logs the devices; `TUFF_SPEECH_TEST_FILE=<audio file>` makes
  recognitions hear that file instead of the microphone (results without making a sound).

## Web Serial, WebHID, WebUSB, Web Bluetooth and Web MIDI

- `Web/Devices/`: `navigator.serial`, `navigator.hid` and `navigator.usb` for secure pages (Flipper Zero and ESP32 flashers,
  NuPhyIO, VIA, Android flashers); WebKit has none of them. `PageDevicesScript` is the page's side, `PageDevices` answers it, `DeviceRegistry` lists what is plugged in (IOKit),
  `SerialConnection` / `HIDConnection` / `USBConnection` are the open devices. Costs a page 0.26 ms: the classes are made on first use.
- **Nothing is pushed at the page.** It asks for the next bytes, reports or plugging in, and Tuff answers when there are some, so a full
  buffer holds the device back and no bytes are dropped.
- **Frames** (`FramePolicy`): every frame has the objects, as in Chrome, and Tuff decides at first use by the rules of Permissions Policy: a frame of the page's
  own site may, another site's needs `allow="usb"`, and a `Permissions-Policy` header can turn one off. Devices are the page's site's, whichever frame asks. A frame
  from another site inside a shadow root is refused even with `allow` (`window[i]` leaves those out, so its iframe can't be told).
- **Extensions'** own pages have the APIs too (`ExtensionManager.extensionPageConfiguration`, and the controller of the context for the popup WebKit makes itself). What a page
  has open closes with its web view (`PageDevices.Ending`), as nobody tells Tuff of a popup closing. Uninstalling forgets the extension's devices.
- **Extensions' service workers** have `hid` and `usb`, without the asking and without `serial`, as in Chrome. The classes come with the shim (`ExtensionShimHost`), and
  the messages go over a `BroadcastChannel` to the hidden relay page (`relayExtensionWorker`), which knows by a Web Lock when the worker has ended. One with a device
  open is kept awake (`keepWorkerAwake`; tested by `make test-full`). Plugging something in doesn't start a sleeping one, as it can in Chrome.
- **Workers:** Momentum's updater opens its port in one, where WebKit runs no user scripts. Once a page has used one of the APIs, `Worker` is
  replaced: its own site's worker scripts start from a blob that sets the APIs up first and talks through the page (`tuffWorker`).
- Error names and wording are Chrome's, because sites compare them ("The port is already open."). So are the 5 seconds a site has to ask after a click.
- **HID reports are checked against the device's descriptor and WebHID's blocklist** (`HIDAccess`): keyboards, mice and security keys never
  reach a page, whatever the user picks. Built-in devices and AirPods' private channels aren't listed.
- The user picks a device on a `Prompt` (`DeviceChooser`; `choicesPlaceholder` makes a card that is about picking). `DevicePermissions` remembers
  it per site and profile in `site-devices.json` if it has a serial number, else until it's unplugged. Settings → Websites → the site lists them.
- Testing without hardware: `TUFF_SERIAL_TEST_PORT=<path>|<vendor>|<product>|<name>` shows a pseudo-terminal as a port; `clickpage <expression>`,
  `choose <n>` and `prompt yes` in `TUFF_DEBUG_SCRIPT` go through the card. `PageDevicesTests` does it in a page and a worker.
- **USB** is IOUSBLib (`USBDeviceIO`), used as libusb and so Chrome use it. IOUSBHost isn't: it needs the whole device to itself before it shows
  its descriptors, which fails when macOS has a driver on it. An interface a driver holds can't be claimed (that takes Apple's
  `com.apple.vm.device-access`). `USBConnection` makes the script's checks again: only claimed interfaces, never a protected class (storage, HID, audio…) or
  a security key on WebUSB's blocklist.
- `USBDevice.reset()` makes the device leave and come back as another on a Mac (`USBDeviceReEnumerate`). `DeviceRegistry.expectReturn` keeps that quiet for
  up to 5 s, and `USBConnection.resume` sets the new one up as the old one was, so for the page it's one device throughout.
- Isochronous transfers (`ReadIsochPipeAsync`) start 4 bus frames ahead or right after the endpoint's last one, as libusb does.
- `TUFF_USB_TEST_PHONE=1` (Debug) plugs in `PretendPhone`, a phone in fastboot mode, which GrapheneOS's installer page and fastboot.js work with. Real USB
  devices are then left alone, as they are in the unit tests: never open or enumerate a developer's own while trying things.
- **Bluetooth** (`navigator.bluetooth`, windows only, what Chrome has without flags): `PageBluetoothScript` in the page, `PageBluetooth` for each page, `BluetoothLink` for each
  device, shared by the pages on it, over a `BluetoothRadio` (`CoreRadio` is CoreBluetooth). It has a context of its own, so using it doesn't replace `Worker`. `tuffKit` is what the scripts share.
  - Tuff turns to the Mac's Bluetooth only when a page's `requestDevice()` shows the card: that makes macOS ask the user. `getAvailability()` doesn't.
  - A page gets only the services it named, never those on the blocklist (`BluetoothBlocklist`: keyboards, security keys, firmware). As in Chrome it has to ask again after a
    reload; `BluetoothGrants` (until Tuff quits) only keeps the device's ID the same.
  - Notifications wait until the page's `await startNotifications()` has gone on, or it would miss the first ones. Unanswered writes wait for room, or CoreBluetooth drops them.
  - `TUFF_BLUETOOTH_TEST=1` (Debug) and the unit tests use `PretendRadio`, a heart rate strap that echoes.
- **Serial ports over Bluetooth** (`BluetoothPorts`, IOBluetooth, as CoreBluetooth has no classic Bluetooth): RFCOMM services of paired devices, for `bluetoothServiceClassId` filters
  and `allowedBluetoothServiceClassIds`. Only looked for when a site names a Bluetooth service or was given such a port before, so flashing over USB never makes macOS ask about
  Bluetooth. A site that names none sees the `/dev/cu.…` macOS makes for a paired device. `BluetoothPipe` joins the channel to a socket `SerialConnection` uses like a terminal
  (`SerialWire`). Remembered by address and service (`Grant.service`). `TUFF_BLUETOOTH_TEST=1` and the tests have `PretendPorts`, a printer that echoes.
- **MIDI** (`requestMIDIAccess`): `PageMIDIScript`, `PageMIDI` for each page, `MIDIHub` over CoreMIDI. A site permission (`SitePermissionKind.midi`), not a device to pick, and one
  answer covers system exclusive messages, as in Chrome. Message times are CoreMIDI's, turned into the page's `performance.now()` by asking Tuff's clock a few times at the start (`setClock`).
  `MIDIStream` cuts what comes in into whole messages. `TUFF_MIDI_TEST=1` and the tests have a `PretendSynth`; the tests never list a developer's own instruments (`MIDIHub.endpoints`).

## Extensions that drive pages, and the `tuff` command

- `chrome.debugger` on the Mac is `Extensions/ExtensionDebugger*.swift` over private WebKit. It works on tabs in every window but Incognito's: the shim names the
  tab as the opener of its `tabs.create` call, so WebKit hands Tuff the tab itself. Pop-ups are reported to extensions as `popup` windows. `rawKeyDown` types nothing (its `keypress` is stopped in the page,
  `setTyping`: WebKit doesn't ask the web view what a key types in a field just focused); the `char` after it does.
- `ExtensionDebuggerPage.swift` has the page's side. Node, object and context numbers carry their script context (`idSpan`); a context has to hold its
  `WKContentWorld`, which WebKit drops with everything in it once nobody does. **Uploads** (`DOM.setFileInputFiles`) are the page's own file picker, answered by Tuff, so the files and
  events are real; each is asked about unless the extension's "Upload files without asking" is on (`ExtensionRecord.uploadsWithoutAsking`).
- **Full-page pictures** stretch the view to the page's height for a moment, under a picture of itself. `_setViewportSizeForCSSViewportUnits:` keeps `100vh` as it was; it
  can't be taken back (zero hangs the page), so `TuffWebView.setFrameSize` keeps it at the view's size from then on.
- Tuff's own commands: `Tuff.waitForSettled` (nothing loading, page quiet), `Tuff.startTrace` / `Tuff.stopTrace`.
- A closed side panel keeps running unless its extension's "Keep working when closed" is off. Extensions with a panel are asked on the install card (`ExtensionInstallChoices`).
- **Other programs** (`Control/`; Settings → Advanced, off until the user lets one in): `tuff` (`desktop/TuffTool`, in `Contents/Helpers`) only passes its words on, over a socket in Tuff's data folder;
  `ControlCommands` says what they mean and what each needs, and `ControlServer` holds that against the program's access (Look only, Ask first, Full access). A new command that
  changes anything, or runs a script, is `.change` and has a `summary` for the card. Who is asking comes from the socket's process and its code signature (`ControlCaller`), never from what it says.
- **Being let in:** the socket is there even while the setting is off, unless "Let new programs ask" is off too. A program that isn't let in gets a card, and Allow turns on as
  much of the setting as it takes, for that program alone (`ControlPrograms.letIn`). The card takes ⌘↩, never ↩: any program can bring it up while the user is typing.
- Tuff links `tuff` into the first terminal folder it may write to at launch (`ControlTool.installIfWanted`, not in Debug builds) and never takes over a link that works or another program's.
- `control.json` (the setting and the programs let in) is deliberately not in backups: a file from elsewhere mustn't let a program in.
- **The test copy** (`TestCopy.swift`, `tuff test start`): this Tuff copied under its own bundle ID, as web apps are (`WebAppInstaller.copyTuff`), with its data in `Test Copy/Data`.
  Its window is see-through and behind everything but passes for the front one, so pages run at full speed; it must never take the focus (`TestCopy.isHidden` before any `activate`).
  No sync, backups, updater or onboarding. Every program let in has full access there, and `tuff -t card yes|no` answers its cards.
- Extensions loaded from a folder pass their console and errors on (`ExtensionCompat.forwardConsole`) only in the test copy or while the setting is on.
- The tool turns off `CODE_SIGN_INJECT_BASE_ENTITLEMENTS`: Xcode's `get-task-allow` would have the release refused by notarization.

## Backup & Restore

- `Backup/Backup.swift` + Settings → Backup & Restore (`Settings/BackupSettings.swift`): one `.tuffbackup`
  file (a zip made by `ditto`, optionally AES-GCM sealed under a PBKDF2 password key, `BackupCrypto`)
  holding the items the user switched on (`BackupItem`). Each item lists the Application Support files it
  owns in `BackupItem.paths`: **a new data file in `Paths.appSupport` needs adding there** or it won't be
  backed up. Cookies are read through `WKHTTPCookieStore` (`cookies.json`); site storage, extension page
  storage, the Sync sign-in, `session-cookies.sealed` and the saved PDF signature (`signature.sealed`) are deliberately not included.
- Restore is staged in `PendingRestore/` and applied at the next launch (`AppDelegate.applicationWillFinishLaunching`,
  before anything reads the files; settings and cookies apply once the app is up), then Tuff relaunches
  itself. Replaced files are kept in `Before Restore/`. Never swap files under the running app: it writes
  its in-memory copies back at quit.
- Testing: `backup <path> [password]` and `restore <path> [password]` in `TUFF_DEBUG_SCRIPT` (restore stages
  and quits; start the build again on the same `TUFF_DATA_DIR` to see it applied). `BackupTests` covers the rest.
