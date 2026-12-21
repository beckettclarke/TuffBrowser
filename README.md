<div align="center">

<img src="website/assets/icon.png" width="112" alt="Tuff icon">

# Tuff

**A native Mac browser with vertical tabs, split view, and Chrome & Firefox extensions.**<br>
Built on the system WebKit. No bundled engine, no third-party frameworks.

[![Latest release](https://img.shields.io/github/v/release/beckettclarke/TuffBrowser?label=release&color=6e5bd8)](https://github.com/beckettclarke/TuffBrowser/releases/latest)
![macOS 15.4+](https://img.shields.io/badge/macOS-15.4%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)

[**Download**](https://github.com/beckettclarke/TuffBrowser/releases/latest) ·
[Website](https://tuffbrowser.beckettclarke.ca) ·
[Release notes](https://github.com/beckettclarke/TuffBrowser/releases) ·
[Build from source](#build-from-source)

<br>

<img src="website/assets/shots/tuff-waves.webp" alt="Tuff with the vertical sidebar: favourites, a space with folders, and a page open">

</div>

<br>

## Why Tuff

- **Small.** The app is a few MB, because it uses the WebKit already on your Mac.
- **Light on memory.** Tabs load lazily, restored tabs stay asleep until clicked, and background
  tabs unload after an idle time you choose.
- **Your extensions.** Install straight from the Chrome Web Store or Firefox Add-ons: the store's
  own button reads **Add to Tuff**.
- **Built-in ad blocker.** EasyList, EasyPrivacy, uBlock's lists and uBO Lite's scriptlets, so
  YouTube works without installing anything.
- **Syncs with Firefox and Zen.** Bookmarks, history, passwords, open tabs and Zen's spaces, through
  a Mozilla account.

<table>
  <tr>
    <td width="50%"><img src="website/assets/shots/tuff.webp" alt="Vertical tabs"></td>
    <td width="50%"><img src="website/assets/shots/tuff-horizontal.webp" alt="Horizontal tabs"></td>
  </tr>
  <tr>
    <td align="center"><b>Vertical tabs</b><br><sub>Favourites, pinned tabs, folders and spaces in a sidebar</sub></td>
    <td align="center"><b>Horizontal tabs</b><br><sub>A classic tab strip with a bookmarks bar, if you prefer</sub></td>
  </tr>
</table>

## A closer look

<table>
  <tr>
    <td width="50%"><img src="website/assets/shots/split-view.webp" alt="Split view"></td>
    <td width="50%"><img src="website/assets/shots/command-bar.webp" alt="Command bar"></td>
  </tr>
  <tr>
    <td align="center"><b>Split view</b><br><sub><code>⌘\</code>, or drag a tab onto half the page</sub></td>
    <td align="center"><b>Command bar</b><br><sub>Search, history, open tabs, menu commands and settings in one box</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="website/assets/shots/extension-prompt.webp" alt="Installing an extension"></td>
    <td width="50%"><img src="website/assets/shots/reader-mode.webp" alt="Reader mode"></td>
  </tr>
  <tr>
    <td align="center"><b>Chrome & Firefox extensions</b><br><sub>Popups, badges, side panels, native messaging</sub></td>
    <td align="center"><b>Reader mode</b><br><sub>Just the article, in the size and colours you like</sub></td>
  </tr>
</table>

<table>
  <tr>
    <td width="33%"><img src="website/assets/shots/settings-theme.webp" alt="Theme settings"></td>
    <td width="33%"><img src="website/assets/shots/settings-privacy.webp" alt="Privacy settings"></td>
    <td width="33%"><img src="website/assets/shots/settings-sync.webp" alt="Sync settings"></td>
  </tr>
  <tr>
    <td align="center"><b>Theme</b><br><sub>Glass, vibrancy, solid or seamless</sub></td>
    <td align="center"><b>Privacy</b><br><sub>History, site data and blocking</sub></td>
    <td align="center"><b>Sync</b><br><sub>Firefox, Zen and other Tuffs</sub></td>
  </tr>
</table>

## Install

Download `Tuff.dmg` from the [latest release](https://github.com/beckettclarke/TuffBrowser/releases/latest)
and drag Tuff to Applications. Releases are signed and notarized, and Tuff updates itself
(Settings → About Tuff has the stable / nightly channel).

Requires an **Apple silicon Mac** with **macOS 15.4 or later** (for WebKit's `WKWebExtension` API).

## Features

<details open>
<summary><b>Tabs, spaces and windows</b></summary>
<br>

| | |
| --- | --- |
| **Sidebar** | Favourites grid (per profile), per-space pinned tabs, tab list, drag to reorder / pin / favourite, hover-reveal when collapsed (`⌘S`) |
| **Spaces** | Two-finger horizontal swipe over the sidebar (tracks your fingers, tint blends between spaces), `⌥⌘←/→`, `⌃1…9`; each space has a name, icon and colour |
| **Profiles** | Every space belongs to a profile (e.g. Home, School). Spaces on the same profile share cookies, sign-ins, site data and the favourites grid; each profile has its own website data store, so Home and School can be signed in to different accounts. Moving a space or tab to another profile reloads its pages with that profile's cookies; deleting a profile deletes its data. Pick a space's profile in its editor (click the space name) or Settings → Spaces |
| **Command bar** | `⌘T` (new tab) / `⌘L` (current tab): search suggestions, history, switch-to-tab, archived tabs. It also runs commands: type a menu command ("reader", "clear history", "new space"), a space's name, or a Settings page ("settings: passwords") |
| **Split view** | `⌘\` opens a page beside the current one, or right-click a tab → **Open in Split View**, drag a tab onto another tab's row, or drag it onto the left or right half of the page. The pair shares one sidebar row; picking either tab shows both. Click a side (or `⌥⌘\`) to give it the keyboard. Drag the divider to resize (double-click evens it up); View → Swap Split Sides. Saved with the session |
| **Peek** | Shift-click a link (or right-click → **Open Link in Peek**) to open it in a card over the page. `Esc` closes it, `⌘↩` keeps it as a tab, `⇧⌘↩` opens it in split view |
| **Tab unloading** | Background tabs unload after the idle time in Settings → Tabs, or sooner when one grows heavy or memory runs short. A site set to never unload (Site Settings → Unloading) keeps its tabs loaded |
| **Tab archive** | Tabs closed by "Close tabs I haven't viewed in" (Settings → Tabs) are kept for 30 days in History → Archived Tabs, and the command bar finds them |
| **Duplicate tabs** | Tabs → Close Duplicate Tabs closes the space's other tabs showing the same address, keeping the selected or last-used one. Pinned tabs, favourites, tabs playing sound and tabs with typed text stay; `⇧⌘T` brings one back |
| **Windows** | File → New Window opens an independent set of tabs, spaces and favourites on the current profile. With Reopen tabs on, open windows come back on launch. The main window keeps its session and reopens from the Dock |
| **Dock menu** | New Tab, New Window, New Incognito Window, the spaces and recently closed tabs, even with no window open |
| **Bookmarks** | `⇧⌘D` to bookmark, a bar in the horizontal layout (`⇧⌘B`), the Bookmarks menu, command bar results, and a manager page (`⌥⌘B`). Import and export the HTML file every browser uses |
| **Web apps** | File → Install Page as App… makes the page an app with its own window, Dock icon and notifications, signed in with your profile's cookies and passwords |

</details>

<details>
<summary><b>Look and feel</b></summary>
<br>

| | |
| --- | --- |
| **Theme** | Settings → Theme: glass / vibrancy / solid / seamless, transparency, blur radius, grain, sheen, tint or per-space colours, page corner radius and gap, presets |
| **Layout** | Vertical sidebar or horizontal tab strip, with an optional bookmarks bar |
| **Reader mode** | Strips a page down to its article, with text size, font and colour controls |
| **Right-click menu** | Tuff's own card, with Back / Forward / Reload and Cut / Copy / Paste as a row of icons, and Download Image in other formats (WebP, PNG, JPEG …). The native menu is a switch away in Settings → General |
| **Picture in picture** | Sites' own PiP buttons and the video context menu work; `⌃⌘P` pops the page's video out or back in. A video playing with sound goes into PiP when you switch away from its tab and comes back when you return |
| **Media player** | A card in the sidebar for whatever a background tab is playing |
| **Keyboard shortcuts** | Settings → Shortcuts & Gestures lists every menu command, searchable, and records a new shortcut for any of them. Menus, tooltips, the command bar and Help → Keyboard Shortcuts always show your current ones |

</details>

<details>
<summary><b>Privacy and blocking</b></summary>
<br>

| | |
| --- | --- |
| **Ad blocker** | Downloads EasyList, EasyPrivacy, the uBlock filter lists and Peter Lowe's list, compiles them into WebKit content rule lists (refreshed twice a day), and runs uBO Lite's scriptlet and procedural-cosmetic rulesets. The page menu turns it off for one site |
| **Blocked count** | The shield in the page menu shows how many requests were stopped on the page, each address once |
| **My filter rules** | Settings → Privacy & Security → My filter rules: your own rules in uBlock Origin / Adblock Plus syntax (`\|\|host^`, `##`, `@@`, `#@#`). Lines Tuff can't use are listed with their number and why. Exceptions also undo the built-in lists' rules |
| **Regional lists** | The lists uBlock Origin offers for German, French, Spanish, Portuguese, Italian, Dutch, Polish, Czech and Slovak, Nordic, Swedish, Russian, Ukrainian, Turkish, Chinese, Japanese and Korean sites. All off; the ones for your Mac's languages come first |
| **Global Privacy Control** | Off by default. Every request carries `Sec-GPC: 1` and `navigator.globalPrivacyControl` is `true` in pages and frames |
| **Incognito** | Private windows that keep nothing when closed |

</details>

<details>
<summary><b>Passwords and autofill</b></summary>
<br>

| | |
| --- | --- |
| **Passwords** | Saved logins, encrypted on your Mac and shared across profiles, offered on sign-in forms |
| **Addresses** | Save addresses (encrypted, per profile), or use your Contacts Me card. Fills name, company, address lines, city, state, postal code, country, phone and email in the section (shipping / billing) you're in. Only fields you can see are filled |
| **Payment cards** | Save cards (the number is checked, the security code is never kept). In a checkout, including a payment provider's frames, Tuff lists them by brand and last four digits, names the site that would get the card, and fills after Touch ID. Only on https pages |

</details>

<details>
<summary><b>PDFs</b></summary>
<br>

| | |
| --- | --- |
| **Markup** | Highlight, underline or strike through in five colours; `⌘Z` / `⇧⌘Z` undo and redo. Marks are real PDF annotations, so they print and show in other apps. A PDF from the web is saved as a copy in Downloads; a file on your Mac only changes when you press Save |
| **Notes** | Click a page and type a note; it sits on the page as a text box that saves and prints with the PDF |
| **Signatures** | Draw your signature or use a picture of it (the paper is made see-through), then drag it into place and resize it. A saved one stays on your Mac, encrypted, out of backups |

</details>

<details>
<summary><b>Downloads, sync and data</b></summary>
<br>

| | |
| --- | --- |
| **Downloads** | A downloads page (`⌥⌘L`). Big files download over several connections at once, and pause / resume across relaunches |
| **Torrents** | A built-in BitTorrent client for magnet links and `.torrent` files. Seeding is off by default |
| **Sync** | Firefox Sync with a Mozilla account: bookmarks, history, passwords, open tabs, Zen's spaces and Send Tab, with Firefox, Zen and other Tuffs. End-to-end encrypted |
| **Import** | Bookmarks, history, passwords, cookies, addresses, cards and open tabs from Chrome, Arc, Brave, Edge, Firefox, Zen, Safari and others |
| **Backup & Restore** | One `.tuffbackup` file, optionally password-protected, holding the things you pick |
| **Translate** | Translate a page with Apple's on-device Translation, or Google's when you choose it |

</details>

<details>
<summary><b>Everything else</b></summary>
<br>

| | |
| --- | --- |
| **Media / DRM** | Presents as Safari and uses WebKit's FairPlay, which Netflix, Spotify, Disney+ and others use for Safari. See [Known limitations](#known-limitations) for Widevine |
| **AppleScript** | A Chrome-style dictionary (`Resources/Tuff.sdef`): windows, `tabs` with `URL` / `title` / `id` / `loading`, `active tab`, `make new tab`, `close`, `reload`, `go back` / `go forward`, `select`. Raycast, Alfred and time trackers that read the current tab work |
| **Crash reports** | After a crash, Tuff says so the next time it opens; read or copy the report, or open a GitHub issue filled in with it. Nothing is sent by itself |
| **Updates** | Release builds check GitHub Releases shortly after launch and then daily, on the stable or nightly channel, and install in place |
| **The basics** | Find in page, zoom, print, full-screen video, camera / mic / location prompts, website notifications, HTTP sign-in, Web Inspector (`⌥⌘I`), session restore, default-browser registration |

</details>

## Extensions

Extensions run on WebKit's WebExtensions implementation, which covers most of the Chrome API.
Install from the **Chrome Web Store** or **Firefox Add-ons**, by link or ID, or load an unpacked
folder. Toolbar popups, badges, context-menu items, shortcuts, options pages, native messaging,
side panels and DevTools pages all work.

Extensions run in every space by default. **Use In** (Settings → Extensions, or right-click an
extension's button) limits one to some profiles or spaces: it is loaded while one of those spaces
is showing and unloaded otherwise, keeping its storage.

<details>
<summary><b>How Tuff fills WebKit's gaps</b></summary>
<br>

When an extension is installed (and again whenever the shim improves) Tuff hooks a small script
(`Extensions/ExtensionCompat.swift`) in ahead of the extension's own code: in its background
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
  WebKit doesn't know, such as `clipboardRead`).

Every extension has a fixed address, so its tabs and page storage survive relaunches: Chrome and
unpacked extensions keep their Web Store ID and a `chrome-extension://<id>/` origin; Firefox ones
get `webkit-extension://<id>/`, with the ID derived from the add-on's slug.

**Side panels.** WebKit has no side panel or sidebar API, so Tuff hosts the panel page itself
(`Extensions/SidePanels.swift`) and the shim supplies `chrome.sidePanel` (`open`, `close`,
`setOptions` / `getOptions` including per-tab panels, `setPanelBehavior` / `getPanelBehavior`)
and `browser.sidebarAction` (`open`, `close`, `toggle`, `isOpen`, `setPanel` / `getPanel`,
`setTitle` / `getTitle`). The shim reaches Tuff by calling `tabs.create` with a private
`tuff-sidepanel:` URL, which Tuff intercepts (no tab opens). One panel shows at a time, `⌥⌘S`
reopens the last one. `onOpened` / `onClosed` never fire, `setIcon` is ignored, and a panel only
ever shows the extension's own pages.

**APIs Tuff supplies itself.** For namespaces WebKit lacks, the shim reaches Tuff the same way
(a private `tuff-api:` URL, `Extensions/ExtensionAPIs.swift`) and Tuff pushes events back through a
hidden relay page (`Extensions/ExtensionEventPush.swift`). Beyond history, downloads, notifications
and the like, this covers:

- `chrome.tabGroups` and `tabs.group` / `ungroup` on sidebar folders, and Firefox
  `contextualIdentities` on profiles (`Extensions/ExtensionGroups.swift`);
- `chrome.privacy`, `chrome.proxy.settings` (HTTP / HTTPS / SOCKS5 servers, no PAC scripts),
  Firefox `browserSettings` and `chrome.fontSettings` (`Extensions/ExtensionSettings.swift`).
  Settings Tuff has a switch for can be changed, and go back when the extension is turned off or
  removed; the rest report what WebKit does;
- `chrome.contentSettings` on the per-site JavaScript, pop-up, camera, microphone, location and
  notification settings; Firefox `theme` (its frame colour tints the window), `find` and
  `clipboard.setImageData`; and `chrome.omnibox`: type an extension's keyword and a space in the
  command bar (`Extensions/ExtensionBrowserAPIs.swift`).

**DevTools extensions.** WebKit loads an extension's `devtools_page` when Web Inspector opens
(`⌥⌘I`), with `devtools.inspectedWindow.eval`, `devtools.panels.create` and `devtools.network`.
There is no Elements sidebar API and no `getResources`.

**Unpacked extensions** get the shim too, without Tuff writing into your folder: they are loaded
from a copy (`~/Library/Application Support/TuffBrowser/Unpacked/<id>`) that is synced from the
folder, `.git` aside, each time the extension loads: at launch, when enabled, and on Reload.

**Scripts registered at run time.** Firefox's `browser.contentScripts.register` and
`userScripts.register`, and Chrome's MV3 `chrome.userScripts`, take inline code, which WebKit's
own API can't. Tuff adds that code to every tab as a user script limited to the requested URLs,
in the page's world or one of its own per extension (`Extensions/ExtensionContentScripts.swift`).
Scripts in that separate world can reach the page's DOM but not the extension APIs, so
`userScripts.configureWorld` messaging (used by Tampermonkey's `GM_*` calls) isn't there yet.

**Request blocking.** WebKit tells extensions about a request only after it has been sent, so
blockers built on `webRequestBlocking` (full uBlock Origin, most Firefox blockers) can't stop
anything; Tuff says so in the install prompt and blocks ads itself instead
(`Web/ContentBlocker.swift`, `Web/AdvancedContentBlocker.swift`). Network filters that rewrite
responses or URLs rather than block (`redirect=`, `removeparam`, `csp=`) are skipped.

**Extension pages and websites.** WebKit only lets an extension's own pages load in a web view
made for that extension. When such a page sends the tab to a website (the "Sign in" button on
1Password's setup page, say) Tuff moves the tab to an ordinary web view; back/forward history
does not survive that hop.

**Desktop-app pairing (native messaging).** Extensions can launch the helper their desktop app
registered for Chrome or Firefox, but the helper decides whether to trust the browser.
1Password's only pairs with a browser that is in `/Applications` and signed with a Developer ID
certificate. Ad hoc and "Apple Development" signatures are refused with "signed in an
unsupported way". With a Developer ID certificate in your keychain, `make install` signs with it
and copies Tuff to `/Applications`; then add Tuff under 1Password → Settings → Browser → Add
Browser. Without one, the extension still works on its own: click its icon and sign in inside it.

</details>

## Known limitations

- **No Widevine.** WebKit only has Apple's FairPlay DRM. Streaming sites that support Safari
  (Netflix, Disney+, Spotify, Apple TV, Prime Video, YouTube) play protected video through it, since
  Tuff presents as Safari. Sites or extensions that require Widevine can't play protected content,
  and there is no way to add it: Google licenses Widevine only to Chromium- and Firefox-based browsers.
- **Full uBlock Origin can't block requests** through WebKit (see above). The built-in blocker covers
  standard filters and uBO Lite's advanced scriptlets.
- **Extension windows.** Extensions can list, create, focus, resize and close normal windows; popup
  requests open normal windows. Moving existing tabs between windows is unsupported. Side panels,
  extension links, index-based compatibility APIs and Zen sidebar sync use the main window.
- **Chrome sync** only works in Chrome itself. Use Import to bring over Chrome's data instead.
- The adjustable blur uses the window server's per-window blur radius (the same call terminals
  use); if it is ever unavailable, pick the Vibrancy style.

## Build from source

Needs Xcode 27 / Swift 6 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
make run          # generate the Xcode project, build Debug, launch
make test         # unit tests
make release      # optimised build + size report
make install      # release build, copied to /Applications
make web          # serve the website at http://127.0.0.1:4173
```

`TuffBrowser.xcodeproj` is generated from `desktop/project.yml` and is not checked in; run
`make gen` and open it in Xcode if you prefer.

<details>
<summary><b>Signing, debug builds and profiles</b></summary>
<br>

Builds are signed ad hoc unless your keychain has a Developer ID certificate, which is picked up
automatically (`desktop/scripts/signing-args.sh`). `SIGN_KIND="Apple Development" make run` signs
with a development certificate instead, which keeps macOS from re-asking for camera / microphone
access after each rebuild.

Debug builds are a separate app (`ca.beckettclarke.TuffBrowser.debug`) with their own profile
(`~/Library/Application Support/TuffBrowser Debug`) and their own WebKit storage, so they can run
next to a Release build without sharing tabs, cookies or extension state. Only one copy of each
runs at a time: opening a second one brings the running copy forward and passes it any links.
Two copies on one profile would run every extension twice over the same storage.

</details>

<details>
<summary><b>Testing without a human</b></summary>
<br>

Debug builds include a small scripting hook (`desktop/TuffBrowser/Support/DebugHooks.swift`) that
drives the app and snapshots its own window, using a throwaway profile:

```bash
desktop/scripts/debug-run.sh "wait 2; open https://example.com; wait 3; snap /tmp/tuff.png; info; quit"
```

Set `TUFF_EXT_DEBUG=1` while installing an extension to also forward its background script's
console output and uncaught errors into the run's log: the quickest way to see why an extension
misbehaves.

</details>

<details>
<summary><b>Releasing</b></summary>
<br>

`desktop/scripts/release.sh` builds `dist/Tuff-<version>.zip` and `dist/Tuff.dmg`. It finds a
Developer ID certificate in the keychain and, if a `tuff-notary` notarytool profile exists,
notarizes and staples the app and DMG. To name them yourself:

```bash
DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)" TEAM_ID=TEAMID NOTARY_PROFILE=my-profile desktop/scripts/release.sh
```

`PUBLISH=1` uploads it as a GitHub Release, tagged `v` + `MARKETING_VERSION`, which is where the
built-in updater looks.

</details>

<details>
<summary><b>Repository layout</b></summary>
<br>

```
desktop/
  TuffBrowser/
    App/          entry point, menus, shortcuts
    Model/        BrowserState (spaces, tabs, session), settings, history, bookmarks, import
    Window/       window chrome, blur, swipe tracking, root layout, web card, prompts
    Sidebar/      sidebar UI, media player
    CommandBar/   ⌘T / ⌘L palette
    Web/          WKWebView configuration, content blocker, autofill scripts, translation
    Extensions/   WKWebExtension host, store installers, compatibility shim, native messaging
    Passwords/    passwords, addresses and cards
    Sync/         Firefox Sync, Zen spaces, Send Tab
    Downloads/    downloads page, multi-connection downloads, BitTorrent engine
    PDF/          PDF viewer, markup, notes, signatures
    Reader/       reader mode
    Screenshot/   screenshots and annotations
    Image/        image viewer
    WebApps/      installed web apps
    Backup/       backup and restore
    Settings/     settings window
    Support/      shared helpers, debug hooks
  TuffBrowserTests/
  Vendor/         Flint auto-updater
  scripts/        build, release, DMG, icon, debug and perf scripts
  project.yml
website/          static website (`make web` to preview locally)
branding/         logo SVG, app icons and favicon
```

</details>
