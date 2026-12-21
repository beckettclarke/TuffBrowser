<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/banner-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/banner-light.webp">
  <img alt="Tuff: a native browser for your Mac" src=".github/assets/banner-dark.webp" width="100%">
</picture>

<br>

**A native Mac browser with vertical tabs, spaces, split view and Chrome & Firefox extensions.**<br>
Built on the WebKit already in macOS: no bundled engine, no third-party frameworks, and an app under 20 MB.

<br>

[![Release](https://img.shields.io/github/v/release/beckettclarke/TuffBrowser?style=flat-square&label=release&labelColor=0a0a0a&color=3a3a3a)](https://github.com/beckettclarke/TuffBrowser/releases/latest) ![macOS](https://img.shields.io/badge/macOS-15.4%2B-0a0a0a?style=flat-square&logo=apple&logoColor=white&labelColor=0a0a0a&color=3a3a3a) ![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-0a0a0a?style=flat-square&labelColor=0a0a0a&color=3a3a3a) ![Engine](https://img.shields.io/badge/engine-WebKit-0a0a0a?style=flat-square&logo=safari&logoColor=white&labelColor=0a0a0a&color=3a3a3a) ![Extensions](https://img.shields.io/badge/extensions-Chrome%20%2B%20Firefox-0a0a0a?style=flat-square&labelColor=0a0a0a&color=3a3a3a) ![Swift](https://img.shields.io/badge/Swift-6-0a0a0a?style=flat-square&logo=swift&logoColor=white&labelColor=0a0a0a&color=3a3a3a)

[Download](https://github.com/beckettclarke/TuffBrowser/releases/latest) · [Website](https://tuffbrowser.beckettclarke.ca) · [Features](#features) · [Extensions](#extensions) · [Settings](#settings) · [Build from source](#build-from-source)

</div>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/previews-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/previews-light.webp">
  <img alt="Four Tuff windows: split view, the command bar, Peek and reader mode" src=".github/assets/previews-dark.webp" width="100%">
</picture>

## Highlights

<table>
  <tr>
    <td width="190"><b>Small and native</b></td>
    <td>Uses the WebKit already on your Mac, so the app is under 20 MB and pages draw the way Safari draws them. Releases are signed and notarized by Apple, and update themselves.</td>
  </tr>
  <tr>
    <td width="190"><b>Spaces and profiles</b></td>
    <td>A sidebar with favourites, pinned tabs and folders. Swipe between spaces with two fingers; each space has its own colour, and each profile its own cookies, so Home and School can be signed in to different accounts.</td>
  </tr>
  <tr>
    <td width="190"><b>Two pages at once</b></td>
    <td>Split view keeps a pair together in one sidebar row. Peek opens a link in a card over the page, to read and close or keep.</td>
  </tr>
  <tr>
    <td width="190"><b>One box for everything</b></td>
    <td>The command bar finds open tabs, history, bookmarks and archived tabs, runs any menu command, and opens any Settings page.</td>
  </tr>
  <tr>
    <td width="190"><b>Your extensions</b></td>
    <td>Install straight from the Chrome Web Store or Firefox Add-ons: the store's own button reads <b>Add to Tuff</b>. Popups, side panels and native messaging work.</td>
  </tr>
  <tr>
    <td width="190"><b>Blocks ads itself</b></td>
    <td>EasyList, EasyPrivacy, uBlock's lists and uBO Lite's scriptlets, compiled for WebKit, so YouTube works without installing anything.</td>
  </tr>
  <tr>
    <td width="190"><b>Syncs with Firefox and Zen</b></td>
    <td>Bookmarks, history, passwords, open tabs and Zen's spaces through a Mozilla account, end-to-end encrypted. Import everything else from Chrome, Arc, Safari and others.</td>
  </tr>
  <tr>
    <td width="190"><b>Light on memory</b></td>
    <td>Restored tabs stay asleep until clicked, and background tabs unload after an idle time you choose, or sooner when memory runs short.</td>
  </tr>
</table>

## Install

1. Download `Tuff.dmg` from the [latest release](https://github.com/beckettclarke/TuffBrowser/releases/latest).
2. Open it and drag **Tuff** to **Applications**.
3. The welcome screen offers to import your tabs, bookmarks, passwords and history from the browser you use now.

Tuff needs an **Apple silicon Mac** with **macOS 15.4 or later** (for WebKit's extension API). It updates itself; Settings → About Tuff switches between the stable and nightly channels.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/layouts-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/layouts-light.webp">
  <img alt="The same window with vertical tabs in a sidebar and with horizontal tabs in a strip" src=".github/assets/layouts-dark.webp" width="100%">
</picture>

### Shortcuts

| Keys | Action |
| --- | --- |
| <kbd>⌘</kbd> <kbd>T</kbd> · <kbd>⌘</kbd> <kbd>L</kbd> | Command bar: a new tab, or the current tab's address |
| <kbd>⌘</kbd> <kbd>S</kbd> | Show or hide the sidebar (it slides out when you point at the edge) |
| <kbd>⌘</kbd> <kbd>\\</kbd> | New split view; <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>\\</kbd> moves the keyboard to the other side |
| <kbd>⇧</kbd> click a link | Open it in Peek. <kbd>⌘</kbd> <kbd>⏎</kbd> keeps it as a tab, <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>⏎</kbd> opens it in split view, <kbd>Esc</kbd> closes it |
| <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>←</kbd> <kbd>→</kbd> · <kbd>⌃</kbd> <kbd>1</kbd>…<kbd>9</kbd> | Previous / next space, or space by number. Two fingers across the sidebar do the same |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>T</kbd> | Reopen the last closed tab |
| <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>R</kbd> | Reader mode |
| <kbd>⌃</kbd> <kbd>⌘</kbd> <kbd>P</kbd> | Picture in picture |
| <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>D</kbd> · <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>B</kbd> | Bookmark this page · all bookmarks |
| <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>L</kbd> | Downloads |
| <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>S</kbd> | The last extension side panel |
| <kbd>⌥</kbd> <kbd>⌘</kbd> <kbd>I</kbd> | Web Inspector |

Every menu command can take a shortcut of your own in Settings → Shortcuts & Gestures; menus, tooltips and the command bar always show the ones you have.

## Features

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/features-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/features-light.webp">
  <img alt="Split screen, app under 20 MB, media player, smart download manager, built-in ad blocker, multiple spaces, DuckDuckGo bangs, reader mode, Chrome and Firefox extensions, turbo downloads, PWAs, screenshots and annotations, Firefox and Zen sync, built-in torrent client, notarized by Apple, Markdown and JSON viewer" src=".github/assets/features-dark.webp" width="100%">
</picture>

<details>
<summary><b>Tabs, spaces and windows</b></summary>
<br>

| | |
| --- | --- |
| **Sidebar** | Favourites grid (per profile), per-space pinned tabs, folders and the tab list. Drag to reorder, pin or favourite. Hidden, it slides out when you point at the edge |
| **Spaces** | A two-finger swipe over the sidebar follows your fingers and blends the tint between spaces. Each space has a name, icon and colour |
| **Profiles** | Every space belongs to a profile (Home, School…). Spaces on a profile share its cookies, sign-ins, site data and favourites; each profile has its own website data store. Moving a space or tab to another profile reloads its pages with that profile's cookies |
| **Command bar** | Search suggestions, history, bookmarks, switch-to-tab and archived tabs. Type a menu command ("reader", "clear history", "new space"), a space's name, or a Settings page ("settings: passwords") |
| **Split view** | Open a page beside the current one, drag a tab onto another tab's row, or onto the left or right half of the page. Picking either tab shows both. Drag the divider to resize; double-click evens it up |
| **Peek** | A link in a card over the page, from a shift-click or the right-click menu |
| **Tab unloading** | Background tabs unload after the idle time in Settings → Tabs, or sooner when one grows heavy or memory runs short. Sites you choose never unload |
| **Tab archive** | Tabs closed for being idle stay in History → Archived Tabs for 30 days, and the command bar finds them |
| **Duplicate tabs** | Tabs → Close Duplicate Tabs keeps the selected or last-used copy. Pinned tabs, favourites, tabs playing sound and tabs with typed text stay |
| **Windows** | New windows have their own tabs, spaces and favourites on the current profile, and come back at launch with Reopen tabs on |
| **Dock menu** | New tab, new window, new Incognito window, the spaces and recently closed tabs, even with no window open |
| **Bookmarks** | A bar in the horizontal layout, the Bookmarks menu, command bar results, and a manager page. Import and export the HTML file every browser uses |
| **Web apps** | File → Install Page as App… gives a site its own window, Dock icon and notifications, signed in with your profile's cookies and passwords |

</details>

<details>
<summary><b>Look and feel</b></summary>
<br>

| | |
| --- | --- |
| **Theme** | Glass, vibrancy, solid or seamless (the window takes the colour of the page's header). Transparency, blur, grain, sheen, a tint or a colour per space, page corner radius and gap |
| **Layout** | A vertical sidebar or a horizontal tab strip, with an optional bookmarks bar |
| **Reader mode** | The article alone, with text size, font and colour controls, and read aloud |
| **Right-click menu** | Tuff's own card, with Back / Forward / Reload and Cut / Copy / Paste as a row of icons, and Download Image as WebP, PNG, JPEG and more. The native menu is a switch away |
| **Picture in picture** | Sites' own buttons work. A video playing with sound pops out when you switch tabs and comes back when you return |
| **Media player** | A card in the sidebar for whatever a background tab is playing |
| **Viewers** | PDFs, pictures, Markdown and JSON open in Tuff's own viewers |

</details>

<details>
<summary><b>Privacy and blocking</b></summary>
<br>

| | |
| --- | --- |
| **Ad blocker** | EasyList, EasyPrivacy, the uBlock filter lists and Peter Lowe's list, compiled into WebKit content rule lists and refreshed twice a day, plus uBO Lite's scriptlet and procedural-cosmetic rulesets. The page menu turns it off for one site and counts what it stopped |
| **My filter rules** | Your own rules in uBlock Origin / Adblock Plus syntax (`\|\|host^`, `##`, `@@`, `#@#`). Lines Tuff can't use are listed with why. Exceptions also undo the built-in lists' rules |
| **Regional lists** | uBlock Origin's lists for other languages, from German and French to Japanese and Korean, off until you want them; the ones for your Mac's languages come first |
| **Global Privacy Control** | Off by default. Every request carries `Sec-GPC: 1` and pages see `navigator.globalPrivacyControl` |
| **Incognito** | Private windows that keep nothing once closed |

</details>

<details>
<summary><b>Passwords and autofill</b></summary>
<br>

| | |
| --- | --- |
| **Passwords** | Saved logins, encrypted on your Mac and offered on sign-in forms in every profile |
| **Addresses** | Saved addresses or your Contacts card fill name, company, address, phone and email, in the shipping or billing section you're in. Only fields you can see are filled |
| **Payment cards** | Listed by brand and last four digits, naming the site that would get the card, and filled after Touch ID. Only on https pages, and the security code is never kept |

</details>

<details>
<summary><b>PDFs</b></summary>
<br>

| | |
| --- | --- |
| **Markup** | Highlight, underline or strike through in five colours. Marks are real PDF annotations, so they print and show in other apps |
| **Notes** | Click a page and type; the note saves and prints with the PDF |
| **Signatures** | Draw one or use a picture of it, then place and resize it. A saved signature stays on your Mac, encrypted, out of backups |

</details>

<details>
<summary><b>Downloads, sync and your data</b></summary>
<br>

| | |
| --- | --- |
| **Downloads** | A downloads page. Big files come over several connections at once, and pause and resume across relaunches |
| **Torrents** | A built-in BitTorrent client for magnet links and `.torrent` files. Seeding is off unless you turn it on |
| **Sync** | Firefox Sync with a Mozilla account: bookmarks, history, passwords, open tabs, Zen's spaces and Send Tab |
| **Import** | Bookmarks, history, passwords, cookies, addresses, cards and open tabs from Chrome, Arc, Brave, Edge, Vivaldi, Opera, Firefox, Zen and Safari |
| **Backup & Restore** | One `.tuffbackup` file, optionally password-protected, with the things you pick |
| **Translate** | Apple's on-device translation, or Google's when you choose it |
| **Crash reports** | After a crash Tuff says so once, and can open a GitHub issue filled in with the report. Nothing is sent by itself |

</details>

## Extensions

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/extensions-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/extensions-light.webp">
  <img alt="Adding Dark Reader from the Chrome Web Store, beside Settings → Extensions" src=".github/assets/extensions-dark.webp" width="100%">
</picture>

Extensions run on WebKit's WebExtensions engine, which covers most of the Chrome API. Install them from the **Chrome Web Store**, **Edge Add-ons** or **Firefox Add-ons**, by link or ID, or load an unpacked folder. Toolbar popups, badges, context-menu items, shortcuts, options pages, side panels, DevTools pages and native messaging all work.

They run in every space unless you say otherwise: **Use In** (right-click an extension's button) limits one to some profiles or spaces, and it unloads elsewhere, keeping its storage.

> [!NOTE]
> WebKit tells extensions about a request only after it is sent, so blockers built on `webRequestBlocking` (full uBlock Origin, most Firefox blockers) can't stop anything. Tuff says so when you install one, and blocks ads itself instead.

<details>
<summary><b>How Tuff fills WebKit's gaps</b></summary>
<br>

When an extension is installed (and again whenever the shim improves) Tuff hooks a small script (`Extensions/ExtensionCompat.swift`) in ahead of the extension's own code, in its background worker or page, its HTML pages and its content scripts. It:

- binds every API function to its namespace. WebKit returns `undefined` from a detached call such as `const getURL = browser.runtime.getURL; getURL('x')`; Chrome and Firefox do not, and many extensions rely on that;
- fills *missing* Chrome- and Firefox-only namespaces and events (`storage.managed`, `webNavigation.onCreatedNavigationTarget`, …) with inert stubs, so an extension that merely references them at startup still loads;
- smooths over small differences (`i18n.getMessage('')`, `requestIdleCallback`, context-menu URL patterns WebKit rejects, `permissions.contains` / `request` / `remove` naming a permission WebKit doesn't know).

Every extension has a fixed address, so its tabs and page storage survive relaunches: Chrome and unpacked extensions keep their Web Store ID and a `chrome-extension://<id>/` origin; Firefox ones get `webkit-extension://<id>/`.

**Side panels.** WebKit has no side panel API, so Tuff hosts the panel itself (`Extensions/SidePanels.swift`) and the shim supplies `chrome.sidePanel` and `browser.sidebarAction`. It reaches Tuff by calling `tabs.create` with a private `tuff-sidepanel:` URL, which Tuff intercepts. One panel shows at a time; `onOpened` / `onClosed` never fire, `setIcon` is ignored, and a panel only shows the extension's own pages.

**APIs Tuff supplies itself.** For namespaces WebKit lacks, the shim reaches Tuff the same way (a private `tuff-api:` URL, `Extensions/ExtensionAPIs.swift`) and Tuff pushes events back through a hidden relay page. Beyond history, downloads and notifications, that covers `chrome.tabGroups` on sidebar folders, Firefox `contextualIdentities` on profiles, `chrome.privacy`, `chrome.proxy.settings` (no PAC scripts), `browserSettings`, `fontSettings`, `contentSettings`, Firefox `theme`, `find` and `clipboard.setImageData`, and `chrome.omnibox` in the command bar.

**DevTools extensions.** WebKit loads an extension's `devtools_page` when Web Inspector opens, with `devtools.inspectedWindow.eval`, `devtools.panels.create` and `devtools.network`. There is no Elements sidebar API and no `getResources`.

**Unpacked extensions** are loaded from a copy (`~/Library/Application Support/TuffBrowser/Unpacked/<id>`), synced from your folder (`.git` aside) at launch, when enabled and on Reload, so Tuff never writes into it.

**Scripts registered at run time.** Firefox's `contentScripts.register` / `userScripts.register` and Chrome's MV3 `chrome.userScripts` take inline code, which WebKit's API can't; Tuff adds it as user scripts limited to the requested URLs (`Extensions/ExtensionContentScripts.swift`). `userScripts.configureWorld` messaging (Tampermonkey's `GM_*` calls) isn't there yet.

**Extension pages and websites.** WebKit only loads an extension's pages in a web view made for that extension. When such a page sends the tab to a website, Tuff moves the tab to an ordinary web view; back/forward history doesn't survive that hop.

**Desktop-app pairing.** Extensions can launch the helper their desktop app registered for Chrome or Firefox, but the helper decides whether to trust the browser. 1Password's only pairs with a browser in `/Applications` signed with a Developer ID certificate, which release builds are; add Tuff under 1Password → Settings → Browser → Add Browser.

</details>

## Settings

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/settings-dark.webp">
  <source media="(prefers-color-scheme: light)" srcset=".github/assets/settings-light.webp">
  <img alt="Settings: Theme, Privacy & Security and Sync" src=".github/assets/settings-dark.webp" width="100%">
</picture>

Settings has a search field that finds any option and scrolls to it, and the command bar opens any page of it. Confirmations and warnings across the app use Tuff's own cards rather than macOS alerts, each showing its keyboard shortcut.

## Known limitations

- **No Widevine.** WebKit only has Apple's FairPlay DRM. Netflix, Disney+, Spotify, Apple TV, Prime Video and YouTube play protected video through it, since Tuff presents as Safari. Sites that require Widevine can't, and Google licenses it only to Chromium- and Firefox-based browsers.
- **Full uBlock Origin can't block requests** through WebKit (see the note above); the built-in blocker covers standard filters and uBO Lite's scriptlets.
- **Extension windows.** Extensions can list, create, focus, resize and close windows, but not move tabs between them. Side panels, index-based APIs and Zen sidebar sync use the main window.
- **Chrome sync** only works in Chrome. Import brings over Chrome's data instead.

## Build from source

Needs Xcode 27 / Swift 6 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
make run          # generate the Xcode project, build Debug, launch
make test         # unit tests
make install      # release build, copied to /Applications
make web          # the website, at http://127.0.0.1:4173
```

`TuffBrowser.xcodeproj` is generated from `desktop/project.yml` and isn't checked in; `make gen` makes it if you'd rather work in Xcode.

<details>
<summary><b>Signing, debug builds and profiles</b></summary>
<br>

Builds are signed ad hoc unless your keychain has a Developer ID certificate, which is picked up automatically (`desktop/scripts/signing-args.sh`). `SIGN_KIND="Apple Development" make run` signs with a development certificate instead, which keeps macOS from re-asking for camera and microphone access after each rebuild.

Debug builds are a separate app (`ca.beckettclarke.TuffBrowser.debug`) with their own profile (`~/Library/Application Support/TuffBrowser Debug`) and WebKit storage, so they run beside a Release build without sharing tabs, cookies or extension state. Only one copy of each runs at a time: opening a second brings the first forward and passes it any links.

</details>

<details>
<summary><b>Testing without a human</b></summary>
<br>

Debug builds include a scripting hook (`desktop/TuffBrowser/Support/DebugHooks.swift`) that drives the app and snapshots its own window, with a throwaway profile:

```bash
desktop/scripts/debug-run.sh "wait 2; open https://example.com; wait 3; snap /tmp/tuff.png 2x; info; quit"
```

Set `TUFF_EXT_DEBUG=1` while installing an extension to forward its background script's console and uncaught errors into the run's log.

</details>

<details>
<summary><b>README images</b></summary>
<br>

```bash
make build
desktop/scripts/readme/shoot.sh                 # real screenshots, dark and light, from the Debug build
node desktop/scripts/readme/compose.mjs         # lays them out into .github/assets
```

`shoot.sh` scripts a fresh profile (favourites, a folder, a few tabs), loads real pages and snaps each scene at 2×, in dark and light. Tuff comes to the front while it runs, so leave the Mac alone for the five minutes it takes. `compose.mjs` renders the banner and the other images with headless Chrome and writes WebP (it needs `cwebp`, from `brew install webp`).

</details>

<details>
<summary><b>Releasing</b></summary>
<br>

`desktop/scripts/release.sh` builds `dist/Tuff-<version>.zip` and `dist/Tuff.dmg`. It finds a Developer ID certificate in the keychain and, if a `tuff-notary` notarytool profile exists, notarizes and staples the app and DMG. `PUBLISH=1` uploads it as a GitHub Release tagged `v` + `MARKETING_VERSION`, which is where the built-in updater looks.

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
    Sidebar/      sidebar, media player
    CommandBar/   ⌘T / ⌘L palette
    Web/          WKWebView setup, content blocker, autofill scripts, translation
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
  scripts/        build, release, DMG, icon, perf, debug and README-image scripts
  project.yml
website/          the website (`make web` to preview)
branding/         logo, app icons, favicon, link preview card
.github/assets/   README images (desktop/scripts/readme)
```

</details>
