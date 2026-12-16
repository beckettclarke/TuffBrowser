# Tuff

A light, glassy macOS browser built on the system WebKit — Arc/Zen-style sidebar, spaces you
swipe between, a themeable translucent window, and Chrome / Firefox extension support.

- **Small**: the release app is a few MB. No bundled engine, no third-party frameworks.
- **Light on memory**: tabs load lazily, restored tabs stay unloaded until clicked, and
  background tabs are put to sleep after a configurable idle time.
- **Requires** an Apple Silicon Mac with macOS 15.4+ (for WebKit's `WKWebExtension` API). Built with Xcode 27 / Swift 6.

## Build & run

```bash
brew install xcodegen
make run        # generate the Xcode project, build Debug, launch
make release    # optimised build + size report
make install    # release build, copied to /Applications
```

Builds are signed ad hoc unless your keychain has a Developer ID certificate, which is picked up
automatically (`scripts/signing-args.sh`). `SIGN_KIND="Apple Development" make run` signs with a
development certificate instead, which keeps macOS from re-asking for camera / microphone
access after each rebuild.

Debug builds are a separate app (`ca.beckettclarke.TuffBrowser.debug`) with their own profile
(`~/Library/Application Support/TuffBrowser Debug`) and their own WebKit storage, so they can run
next to a Release build without sharing tabs, cookies or extension state. Only one copy of each
runs at a time: opening a second one (say, `/Applications/Tuff.app` while the one in `build/` is
open) brings the running copy forward and passes it any links. Two copies on one profile would
run every extension twice over the same storage, which leaves 1Password unresponsive.

`TuffBrowser.xcodeproj` is generated from `project.yml` and is not checked in; run `make gen`
and open it in Xcode if you prefer.

## What's in it

| Area | Notes |
| --- | --- |
| Sidebar | Favourites grid (per profile), per-space pinned tabs, tab list, drag to reorder / pin / favourite, hover-reveal when collapsed (`⌘S`) |
| Spaces | Two-finger horizontal swipe over the sidebar (tracks your fingers, tint blends between spaces), `⌥⌘←/→`, `⌃1…9`; each space has a name, icon and colour |
| Profiles | Every space belongs to a profile (e.g. Home, School). Spaces on the same profile share cookies, sign-ins and site data, and the favourites grid; each profile has its own website data store, so Home and School can be signed in to different accounts. The first profile keeps the browser's original data. Moving a space or tab to another profile reloads its pages with that profile's cookies; deleting a profile deletes its data. Pick a space's profile in its editor (click the space name) or Settings → Spaces |
| Command bar | `⌘T` (new tab) / `⌘L` (current tab): search suggestions, history, switch-to-tab, archived tabs. It also runs commands: type a menu command ("reader", "clear history", "new space"), a space's name, or a Settings page ("settings: passwords") |
| Peek | Shift-click a link (or right-click → **Open Link in Peek**) to open it in a card over the page. `Esc` closes it, `⌘↩` keeps it as a tab, `⇧⌘↩` opens it in split view |
| Tab archive | Tabs closed by "Close tabs I haven’t viewed in" (Settings → Tabs) are kept for 30 days in History → Archived Tabs, and the command bar finds them |
| AppleScript | A Chrome-style dictionary (`Resources/Tuff.sdef`): windows, `tabs` with `URL` / `title` / `id` / `loading`, `active tab`, `active tab index`, `make new tab`, `close`, `reload`, `go back` / `go forward`, `select`. Raycast, Alfred and time trackers that read the current tab work |
| Split view | `⌘\` opens a page beside the current one (type an address, or pick an open tab), right-click a tab → **Open in Split View**, drag a tab onto the middle of another tab's row, or drag it onto the left or right half of the page (VS Code style; over a split, it takes that side's place). The pair shares one sidebar row, two halves as in Arc; dragging a half elsewhere in the list takes it out. Each space keeps its pair: picking either tab shows both again, any other tab shows on its own. Click a side (or `⌥⌘\`) to give it the keyboard; it gets an outline, and the toolbar, find and menus act on it. Drag the divider to resize (double-click evens it up); View → Swap Split Sides; `⌘\` again, or closing either tab, goes back to one page. Saved with the session |
| Appearance | Settings → Theme: glass / vibrancy / solid / seamless, transparency, blur radius, grain, sheen, tint or per-space colours, page corner radius and gap, presets |
| Extensions | Install from the Chrome Web Store or Firefox Add-ons (the store's own "Add to Chrome" / "Add to Firefox" button reads "Add to Tuff", or "Remove from Tuff" once installed), by link / ID, or load unpacked. Toolbar popups, badges, context-menu items, shortcuts, options pages, native messaging, side panels |
| Extension linking | Extensions run in every space by default. **Use In** (Settings → Extensions, or right-click an extension's button) limits one to some profiles and/or spaces: it is loaded while one of those spaces is showing and unloaded otherwise, keeping its storage |
| Side panels | Chrome `side_panel` / `chrome.sidePanel` and Firefox `sidebar_action` / `browser.sidebarAction` extensions open in a resizable panel to the right of the page: from the extension's button (or its right-click menu), or `⌥⌘S` for the last one used |
| Media / DRM | Presents as Safari and uses WebKit's FairPlay, which is what Netflix, Spotify, Disney+ etc. use for Safari. Widevine does not exist on WebKit (see Known limitations) |
| Picture in picture | Sites' own PiP buttons and the video context menu work; `⌃⌘P` (or the tab's right-click menu) pops the page's video out or back in. A video playing with sound goes into PiP when you switch away from its tab and comes back when you return (Settings → Tabs → Video). Tabs in PiP are never unloaded |
| Duplicate tabs | Tabs → Close Duplicate Tabs (also in the command bar and a tab's right-click menu) closes the space's other tabs showing the same address, keeping the selected or last-used one. Pinned tabs, favourites, tabs playing sound and tabs with typed text stay; ⇧⌘T brings one back |
| Tab unloading | Background tabs unload after the idle time in Settings → Tabs, or sooner when one grows heavy or memory runs short. A site set to never unload (Site Settings → Unloading) keeps its tabs loaded; Settings → Tabs → Memory lists those sites |
| My filter rules | Settings → Privacy & Security → My filter rules: your own rules in uBlock Origin / Adblock Plus syntax (`||host^`, `##`, `@@`, `#@#`), applied with the button or on leaving the editor, in a rule list of their own. Lines Tuff can't use are listed with their number and why. Exceptions also undo the built-in lists' rules, which are rebuilt from their cached copies when one changes |
| Regional filter lists | Settings → Privacy & Security → Lists for other languages: the lists uBlock Origin offers for German, French, Spanish, Portuguese, Italian, Dutch, Polish, Czech and Slovak, Nordic, Swedish, Russian, Ukrainian, Turkish, Chinese, Japanese and Korean sites. All off; the ones for the Mac's languages come first. Each is fetched, updated and compiled on its own, and keeps its last copy when it can't be fetched |
| Blocked count | The shield in the page menu shows how many requests the ad blocker stopped on the page, each address once. It starts again with each page (going Back included) and isn't shown while blocking is off for the site |
| Global Privacy Control | Settings → Privacy & Security → Tracking (off by default): every request carries `Sec-GPC: 1` (pages, frames, images, scripts, fetches, workers' requests) and `navigator.globalPrivacyControl` is `true` in pages and frames. Workers don't see the property: WebKit runs no scripts of Tuff's in them. Extensions read it from `privacy.network.globalPrivacyControl` |
| PDF markup | The highlighter in the PDF toolbar (or right-click selected text): highlight, underline or strike through in five colours. With the tool on, selecting text marks it and clicking a mark takes it off; ⌘Z / ⇧⌘Z undo and redo. Marks are real PDF annotations, so they print and show in other apps. A PDF from the web is saved as a copy in Downloads, a file on this Mac only changes when you press Save; closing the tab or an Incognito window, leaving the PDF, reloading, unloading the tab, deleting its space or quitting first asks Save / Don't Save. A signed PDF warns that its signature won't match once changed |
| PDF notes | The note button in the PDF toolbar (or right-click a page → Add Note Here…): click a page and type a note into Tuff's card; it sits on the page as a text box that saves and prints with the PDF. Click a note to change its words or delete it; ⌘Z undoes either. Saved like marks |
| PDF signatures | The signature button in the PDF toolbar: draw your signature on Tuff's card or use a picture of it (the paper is made see-through), then drag it into place and resize it from its corner; ⌘Z undoes each move. It goes into the PDF as a picture of your handwriting, not a certified digital signature. A saved one stays on this Mac, encrypted, out of backups, and can be deleted from the same menu; Incognito only keeps a new one if you tick the box |
| Bookmarks file | Bookmarks → Import Bookmarks… / Export Bookmarks… (and Settings → Import) read and write the HTML file every browser uses, folders, dates and the bookmarks bar included. An import goes in its own folder, and pages already bookmarked aren't added twice |
| Browser basics | Downloads, find in page, zoom, print (pages, PDFs and pictures, fitted to the page), full-screen video, camera / mic / location prompts, website notifications (no push), HTTP auth, Web Inspector (`⌥⌘I`), session restore, default-browser registration |
| Address autofill | Settings → Passwords → Addresses: save addresses (encrypted, per profile), and optionally use your Contacts Me card. Picking one under a form field fills name, company, address lines, city, state, postal code, country, phone and email, text boxes and drop-downs alike, in the section (shipping / billing) you're in. Only fields you can see are filled: never hidden, see-through, clipped or off-page ones |
| Card autofill | Settings → Passwords → Payment cards: save cards (encrypted, per profile; the number is checked, the security code is never kept). In a checkout's card fields, including a payment provider's frames (one per field, as Stripe and Braintree use), Tuff lists them by brand and last four digits, names the site that would get the card, and fills after Touch ID or your Mac's password. Only on secure (https) pages; never the security code |
| Web apps | File → Install Page as App… makes the page an app with its own window and Dock icon. It offers the saved passwords of the profile it was installed from for its own site, and a password saved in it goes into Tuff's, which syncs and backs it up |
| Dock menu | Right-click Tuff's Dock icon for New Tab, New Incognito Window, the spaces (pick one to switch to it) and recently closed tabs, even with no window open |
| Crash reports | After a crash, Tuff says so once the next time it opens; read or copy the report, or open a GitHub issue filled in with it. Recent ones are in Settings → About. Nothing is sent by itself |
| Keyboard shortcuts | Settings → Shortcuts & Gestures lists every menu command by menu, searchable, and records a new shortcut for any of Tuff's own, clears one or restores it (one at a time or all). A combination another command has is offered to move; ones macOS or typing needs (⌘C, ⌘Q, ⌘Tab, a letter without ⌘ / ⌃) and extensions' shortcuts are refused. Menus, tooltips, the command bar and Help → Keyboard Shortcuts show the current ones |
| Updates | Built in (Flint, `desktop/Vendor/Flint`): release builds check GitHub Releases shortly after launch and then daily, on the stable or nightly channel, and install in place. Settings → About Tuff has the channel, the daily check and "Check Now" |

## Extension compatibility

Extensions run on WebKit's WebExtensions implementation, which covers most of the Chrome API
but not everything, and behaves differently in a few places. When an extension is installed
(and again whenever the shim improves) Tuff hooks a small script
(`Extensions/ExtensionCompat.swift`) in ahead of the extension's own code — in its background
worker or page, its HTML pages and its content scripts. It:

- binds every API function to its namespace. WebKit returns `undefined` from a detached call
  such as `const getURL = browser.runtime.getURL; getURL('x')`; Chrome and Firefox do not, and
  many extensions rely on that;
- fills *missing* Chrome- and Firefox-only namespaces and events (`storage.managed`,
  `webNavigation.onCreatedNavigationTarget`, …) with inert stubs, so an extension that merely
  references them at startup still loads. Features that genuinely depend on those APIs will
  not work;
- smooths over small differences (`i18n.getMessage('')`, `requestIdleCallback`, context-menu
  URL patterns WebKit rejects, `permissions.contains` / `request` / `remove` naming a permission
  WebKit doesn't know, such as `clipboardRead`, which WebKit throws on instead of answering).

Every extension has a fixed address, so its tabs and page storage survive relaunches: Chrome and unpacked extensions keep their Web Store ID and a `chrome-extension://<id>/` origin; Firefox ones get `webkit-extension://<id>/`, with the ID derived from the add-on's slug.

**Side panels.** WebKit has no side panel or sidebar API, so Tuff hosts the panel page itself
(`Extensions/SidePanels.swift`) and the shim supplies `chrome.sidePanel` (`open`, `close`,
`setOptions` / `getOptions` including per-tab panels, `setPanelBehavior` / `getPanelBehavior`)
and `browser.sidebarAction` (`open`, `close`, `toggle`, `isOpen`, `setPanel` / `getPanel`,
`setTitle` / `getTitle`). The shim reaches Tuff by calling `tabs.create` with a private
`tuff-sidepanel:` URL, which Tuff intercepts (no tab opens); that is the one call every extension
context can make without a permission. One panel shows at a time. `onOpened` / `onClosed` never
fire, `setIcon` is ignored, and a panel only ever shows the extension's own pages (links to
websites open as tabs).

**APIs Tuff supplies itself.** For namespaces WebKit lacks, the shim reaches Tuff the same way
(a private `tuff-api:` URL, `Extensions/ExtensionAPIs.swift`) and Tuff pushes events back through a
hidden relay page (`Extensions/ExtensionEventPush.swift`). Beyond history, downloads, notifications
and the like, this covers:

- `chrome.tabGroups` and `tabs.group` / `ungroup` on sidebar folders (grouping pins a tab into the
  folder), and Firefox `contextualIdentities` on profiles (`Extensions/ExtensionGroups.swift`);
- `chrome.privacy`, `chrome.proxy.settings` (HTTP / HTTPS / SOCKS5 servers, no PAC scripts),
  Firefox `browserSettings` and `chrome.fontSettings` (`Extensions/ExtensionSettings.swift`).
  Settings Tuff has a switch for can be changed, and go back when the extension is turned off or
  removed; the rest report what WebKit does and can't be changed;
- `chrome.contentSettings` on the per-site JavaScript, pop-up, camera, microphone, location and
  notification settings; Firefox `theme` (its frame colour tints the window), `find` and
  `clipboard.setImageData`; and `chrome.omnibox`: type an extension's keyword and a space in the
  command bar (`Extensions/ExtensionBrowserAPIs.swift`).

**DevTools extensions.** WebKit loads an extension's `devtools_page` when Web Inspector opens
(`⌥⌘I`), with `devtools.inspectedWindow.eval`, `devtools.panels.create` and `devtools.network`.
There is no Elements sidebar API and no `getResources`.

**Unpacked extensions** get the shim too, without Tuff writing into your folder: they are loaded
from a copy (`~/Library/Application Support/TuffBrowser/Unpacked/<id>`) that is synced from the
folder, `.git` aside, each time the extension loads — at launch, when enabled, and on Reload.

**Scripts registered at run time.** Firefox's `browser.contentScripts.register` and
`userScripts.register`, and Chrome's MV3 `chrome.userScripts`, take inline code, which WebKit's
own API can't. Tuff adds that code to every tab as a user script limited to the requested URLs,
in the page's world or one of its own per extension (`Extensions/ExtensionContentScripts.swift`).
Scripts in that separate world can reach the page's DOM but not the extension APIs, so
`userScripts.configureWorld` messaging (used by Tampermonkey's `GM_*` calls) isn't there yet.
Scripts they insert into the page run even under the page's Content Security Policy, as in Firefox.

**Request blocking.** WebKit tells extensions about a request only after it has been sent, so
blockers built on `webRequestBlocking` (full uBlock Origin, most Firefox blockers) can't stop
anything; Tuff says so in the install prompt. Tuff blocks ads itself instead
(`Web/ContentBlocker.swift`, Settings › Privacy): it downloads EasyList, EasyPrivacy, the uBlock
filter lists and Peter Lowe's list, translates them into WebKit content rule lists
(`Web/FilterListParser.swift`), compiles them (cached; refreshed twice a day) and adds them to
every tab, Incognito included. The page menu turns it off for one site. Tuff also runs the
maintained uBlock Origin Lite scriptlet and procedural-cosmetic rulesets itself
(`Web/AdvancedContentBlocker.swift`), so YouTube and other sites that need more than request
blocking work without installing uBO. Network filters that rewrite responses or URLs rather than
block (`redirect=`, `removeparam`, `csp=`) are still skipped.

**Extension pages and websites.** WebKit only lets an extension's own pages load in a web view
made for that extension. When such a page sends the tab to a website (the "Sign in" button on
1Password's setup page, say) Tuff moves the tab to an ordinary web view; back/forward history
does not survive that hop.

**Desktop-app pairing (native messaging).** Extensions can launch the helper their desktop app
registered for Chrome or Firefox, but the helper decides whether to trust the browser.
1Password's only pairs with a browser that is in `/Applications` and signed with a Developer ID
certificate (or distributed through the App Store) — ad hoc and "Apple Development" signatures
are refused with "signed in an unsupported way". With a Developer ID certificate in your
keychain, `make install` signs with it and copies Tuff to `/Applications`; then add Tuff under
1Password → Settings → Browser → Add Browser. Without one, the extension still works on its
own: click its icon and sign in to your account inside the extension.

## Releasing

`desktop/scripts/release.sh` builds `dist/Tuff-<version>.zip` and `dist/Tuff.dmg`. For distribution outside your own Mac, sign and notarize:

```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" TEAM_ID=TEAMID NOTARY_PROFILE=my-profile desktop/scripts/release.sh
```

## Testing without a human

Debug builds include a small scripting hook (`desktop/TuffBrowser/Support/DebugHooks.swift`) that drives the app
and snapshots its own window, using a throwaway profile:

```bash
desktop/scripts/debug-run.sh "wait 2; open https://example.com; wait 3; snap /tmp/tuff.png; info; quit"
```

Set `TUFF_EXT_DEBUG=1` while installing an extension to also forward its background
script's console output and uncaught errors into the run's log — the quickest way to see why
an extension misbehaves.

## Layout

```
desktop/
  TuffBrowser/
    App/         entry point, menus
    Model/       BrowserState (spaces, tabs, session), Tab, Space, settings, history, favicons, downloads
    Window/      window chrome, blur, traffic lights, swipe tracking, root layout, web card
    Sidebar/     sidebar UI
    CommandBar/  ⌘T / ⌘L palette
    Web/         WKWebView configuration and delegates
    Extensions/  WKWebExtension host, store installers, compatibility shim, native messaging
    Settings/    settings window
  TuffBrowserTests/
  Vendor/        Flint auto-updater
  scripts/       build, release, DMG, icon, debug scripts
  project.yml
website/         static multi-page website (`make web` to preview locally)
branding/        shared logo SVG, app icons, and favicon
```

## Known limitations

- **One normal browser window**, plus any number of Incognito windows. Spaces take the place of
  extra windows. For extensions this means:
  - `windows.getAll` / `getCurrent` / `getLastFocused` return that window (and Incognito windows,
    for extensions allowed in Incognito). Every normal tab, in every space, is in window 1.
  - `windows.create` with URLs opens them as tabs in the main window, side by side, and brings the
    first forward; `type: "popup"` does the same (no popup windows). `incognito: true` opens an
    Incognito window. The new window's size, position and state (`left`, `top`, `width`,
    `height`, `state`) are ignored: they belong to the user's window.
  - `windows.update` acts on the one window (focus, move, resize, minimise, full screen), and
    `windows.remove` closes it without losing any tabs: it comes back from the Dock.
- **No Widevine.** WebKit only has Apple's FairPlay DRM. Streaming sites that support Safari
  (Netflix, Disney+, Spotify, Apple TV, Prime Video, YouTube) play protected video through it, since
  Tuff presents as Safari. Sites or extensions that require Widevine (some smaller streaming
  services, and extensions that check for `com.widevine.alpha` through
  `navigator.requestMediaKeySystemAccess`) can't play protected content, and there is no way to
  add it: Google licenses Widevine only to Chromium- and Firefox-based browsers.
- The adjustable blur uses the window server's per-window blur radius (the same call
  terminals use); if it is ever unavailable, pick the Vibrancy style.
- Bookmarks have a bar (horizontal layout), a menu and command-bar results, but no manager page. The built-in blocker covers standard filters and uBO Lite's advanced
  scriptlets; full uBlock Origin still cannot block network requests through WebKit.
