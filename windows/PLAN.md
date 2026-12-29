# Tuff for Windows: plan

> Historical notes for the former C# implementation. See [README.md](README.md) for the Rust app, current build instructions and known gaps.

Windows 11, x64 and ARM64. The goal is every feature of the Mac app, with the same look and the same data
formats. Written December 2026 against Tuff 1.2.0. What works so far is under [Where it is](#where-it-is).

## The approach

| Part | Choice |
| --- | --- |
| Web engine | **WebView2** (Edge's Chromium, updated by Microsoft) |
| Interface | **C# and WinUI 3** (Windows App SDK) |
| Logic | **The Mac app's Swift code**, built for Windows as a helper process, `tuff-core.exe` |
| Ad blocking and page scripts | **A built-in extension**, "Tuff Shield" |
| Users' extensions | WebView2's extension support, plus a compatibility layer like the Mac's |
| Updates | Velopack, from this repo's GitHub Releases |

Four things could sink this, so phase 0 tests them before anything else is built.

### Why WebView2

- It keeps Tuff's promise: a small app with no engine of its own. Microsoft ships the engine's security fixes.
- **CEF** is the fallback. Each version is about a 140 MB compressed download, and we'd have to ship every
  Chromium security fix ourselves. Its official builds also lack H.264 / AAC, so we'd have to build it too. It does have
  real extension popups.
- **A Chromium fork** gives the most control, but rebasing and building Chromium for every security release
  is too much for a project this size.

### Why a Swift core with a C# interface

- About 29,000 lines of `desktop/` and `shared/` import no UI or WebKit framework. They hold the parts that
  are hardest to get right twice: sync merging, the password format, filter parsing, import decryption, torrents. One copy
  means one place to fix bugs, and devices that sync can't disagree about the rules.
- About 87,000 lines are in files that use AppKit or SwiftUI. Most of that is rewritten.
- About 12,700 lines are JavaScript, HTML and CSS inside Swift strings (History, Downloads, Bookmarks,
  Markdown, JSON, reader, autofill, the extension shim). Most of it carries over.
- Swift for the interface too was ruled out: the WinUI bindings for Swift were last seen on Windows App SDK 1.5-preview,
  while the SDK is now at 2.x.
- The core is a process, not a DLL. Swift's main actor needs a main thread of its own, a crash in it can't
  take the windows down, and it can run and be tested on a Mac. It talks JSON over inherited pipes, which no other program can open.
- If the core fails its phase 0 test, the same logic is ported to C# against the existing unit tests.

## Where it is

First run on a real PC (Windows 11 x64, WebView2 159) on 23 December 2026.

| Phase 0 test | So far |
| --- | --- |
| 1. Extensions | Dark Reader installs, and its popup acts on the page behind it. The others are untried |
| 2. Swift core | **Passed** on x64: all 140 tests, the torrent engine's among them. No fake Firefox account has synced on Windows |
| 3. Window | Cards, side by side and rounded pages draw right. Scrolling at 120 Hz, IME, drag and drop and touch are untried |
| 4. Sites | YouTube plays. Google's sign-in page opens, but nobody has signed in. Widevine **and** PlayReady are both offered. The rest are untried |

Phases 1 to 8 are built, without the phase 0 checks still open above. `MAC-DIFFERENCES.md` has the whole list of what differs from the
Mac and why, what only a person can try, and what to check on the Mac. Before a public beta:

- signing and the first release (both need the user);
- those checks by hand, above all signing in to Google, a film on Netflix, and the 20 most used extensions;
- phase 9: accessibility, touch, high contrast and several monitors haven't been gone through;
- **the installer's size:** 119 MB, twice the target. Most of it is .NET, the Windows App SDK and Swift's Foundation (38 MB of ICU data
  unpacked), all shipped with the app. Trimming .NET is the first thing to try. Speed and memory haven't been measured against Edge.

## Phase 0: four tests before committing

Each is a throwaway program with a pass mark.

1. **Extensions.** Load Bitwarden, 1Password, uBlock Origin Lite, Dark Reader, TuffAgent and Claude in Chrome with a first
   version of the compatibility layer.
   *Pass:* popups act on the page behind them, Bitwarden signs in and unlocks, a side panel opens, native messaging
   reaches 1Password, and TuffAgent drives a page.
2. **Swift core.** Build `shared/TuffKit` without its WebKit and CloudKit files, plus the torrent engine, on Windows
   for x64 and ARM64.
   *Pass:* the sync, password, filter, bookmark, import and torrent tests pass, and a fake Firefox account syncs.
3. **Window.** A WinUI 3 window with a sidebar, two pages side by side and a rounded page.
   *Pass:* a card, blur and slide-out sidebar draw over a playing video, scrolling keeps up with Edge at 120 Hz, and typing,
   IME, drag and drop and touch work.
4. **Sites.** Google sign-in, Gmail, Netflix, Disney+, Spotify, YouTube, Teams, a passkey.
   *Pass:* all work without disguising the browser.

**If one fails:** 1 or 4 means running the same test on CEF, then choosing between CEF and a stated gap. 2 means
a C# core. 3 means a plain Win32 window with its own composition.

### What is known about these risks

- WebView2 has no extension buttons, popups or side panels. A popup can be shown in a web view of our own, but then it
  [sees itself as the current tab](https://github.com/MicrosoftEdge/WebView2Feedback/issues/3855), and a
  [side panel looks like a tab](https://github.com/MicrosoftEdge/WebView2Feedback/issues/5805) to the extension.
- Other WebView2 browsers have got [MV3 workers, content scripts and store IDs working](https://github.com/Maxaubert/Flare-Browser/pull/2)
  and [popups acting on the right tab](https://github.com/gustavohrm/haku/pull/20). What they couldn't fix is calls from background workers. Tuff already
  rewrites extension packages to put a script ahead of the worker's own, which should reach those too.
- Microsoft's docs say [Google sign-in is disabled in WebView2](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/browser-features).
  This is the test most likely to change the engine choice.
- Widevine is an [open request](https://github.com/MicrosoftEdge/WebView2Feedback/issues/4828) for WebView2; the reporter says PlayReady
  works. Sites that only use Widevine on Windows may not play.
- Any `WebResourceRequested` filter can [leave Gmail's service worker stuck](https://github.com/MicrosoftEdge/WebView2Feedback/issues/5764),
  even one that matches nothing. **Website tabs must never have one.** The design below avoids it.

## How it fits together

```
Tuff.exe  (C#, WinUI 3)          windows, tabs, menus, settings, viewers
 ├─ WebView2: website tabs        one WebView2 profile per Tuff profile
 │   ├─ Tuff Shield               blocking, hiding, autofill, page scripts
 │   └─ the user's extensions     each with the compatibility layer added
 ├─ WebView2: tuff:// pages       separate views, never used for websites
 ├─ tuff-core.exe  (Swift)        sync, passwords, history, bookmarks, filters, import
 └─ tuff-core.exe --torrents      the torrent client, started only when torrents are used
```

- **Tuff Shield** takes the place of WebKit's rule lists and isolated scripts. Requests are blocked by
  `declarativeNetRequest` inside the browser, so the app sees no per-request traffic. Hiding, scriptlets and autofill are content
  scripts in the extension's own world, which pages can't reach. (Scripts WebView2 adds itself run in the page's world.)
  - Tuff already downloads uBO Lite's Chromium build for its scriptlets; its request rules come in the same place. The user's own and
    regional lists go through `FilterListParser` with a new output format, within Chromium's rule limits.
  - The Sec-GPC header, HTTPS upgrades and tracking parameters are also rules here.
  - It messages the app through one hidden page of its own. Which site a password request comes from is taken from the browser's
    `sender.origin`, never from what the page says.
- **`tuff://` pages** live in their own web views, so website tabs need no request filter and never get the privileged bridge.
- **DevTools protocol** covers what WebView2 has no API for, such as full-page screenshots and `chrome.debugger`. It's attached only
  while in use: some sites treat an attached debugger as a bot.

## Repo

- `windows/`: `Tuff.App` (C#), `Tuff.Tests`, `Shield/`, `installer/`.
- `core/`: a Swift package with the pipe protocol, compiling `shared/TuffKit` and the code moved out of `desktop/` (torrent
  engine, import, backup format).
- `shared/WebAssets/`: the JavaScript, HTML and CSS now inside Swift strings, as files all apps load.
- `shared/HostContract.swift` stays the boundary. CryptoKit becomes swift-crypto on Windows, and the torrent engine's use of Apple's Network
  framework (3 files) is met by a stand-in for it over Windows' sockets (`core/Sources/Shims/Network`).
- The Mac and iPhone apps must keep building and passing tests after each move.

## Feature parity

**Same**: carries over or has a direct equivalent. **Rebuilt**: same feature, new implementation. **Differs**: users will notice.

### Tabs and windows

| Feature | Windows | |
| --- | --- | --- |
| Sidebar, favourites, folders, spaces, profiles | WinUI views; a WebView2 profile each | Rebuilt |
| Horizontal tabs, bookmarks bar, split view, Peek | WinUI | Rebuilt |
| Command bar, bangs, calculator, suggestions | Core logic, new view | Rebuilt |
| Swipe between spaces | Precision touchpads and touch | Rebuilt |
| Tab unloading, archive, duplicates, session restore | `TrySuspendAsync`, then closing the view. A restored tab's back / forward list needs the DevTools protocol or a list of our own | Rebuilt |
| Incognito | An InPrivate profile | Same |
| Dock menu | Taskbar jump list | Differs |
| Menu bar | A Tuff menu button, same commands; Alt opens it | Differs |
| Task Manager | WebView2's process information | Rebuilt |
| Web apps | A shortcut with its own taskbar identity that starts `Tuff.exe` in app mode, with its own data. No copied app bundle | Rebuilt |

### Look

| Feature | Windows | |
| --- | --- | --- |
| Glass, Vibrancy | Acrylic and Mica | Differs |
| Solid, Seamless, tint, grain, page corners | Same settings | Rebuilt |
| `Prompt` cards, right-click card | WinUI; `ContextMenuRequested` gives the page's items | Rebuilt |
| Loading backdrop, animations | Windows composition | Rebuilt |

### Pages

| Feature | Windows | |
| --- | --- | --- |
| Reader, Markdown, JSON, text viewers | Same web code | Same |
| History, Bookmarks, Downloads pages | Same web code | Same |
| Site settings, permissions, zoom, find, printing | WebView2 APIs | Rebuilt |
| Picture in picture, media player card | Same page scripts | Same |
| PDF viewer, markup, notes, signatures | pdf.js shows them, pdf-lib writes the changes into the file (both fetched and checked by `scripts/pdfjs.ps1`). Not PDFium: that needs its own native build and drawing code, for the same result | Rebuilt |
| Image viewer, image conversion, screenshots and editor | Pages of the app's own (`Pages/viewers`), drawn by the browser itself; Windows' codecs for GIF and its text recognition | Rebuilt |
| Office documents | macOS draws them with Quick Look. Windows has no equal without Office: open in the default app | Differs |
| Translate | On device with Mozilla's Bergamot models in place of Apple's; Google's still optional | Rebuilt |
| Speech to text | Whisper on the PC (60 MB, downloaded once after asking), with the same microphone order: Windows' own needs its online speech setting and always uses its own microphone | Rebuilt |
| Page assistant | Apple's on-device model has no equal on most PCs. Windows' own, on Copilot+ PCs, is only for packaged apps that Microsoft has given a token, and WebView2's never answers, so it's hidden | Differs |

### Privacy, passwords, extensions

| Feature | Windows | |
| --- | --- | --- |
| Ad and tracker blocking, scriptlets, My filter rules | Tuff Shield | Rebuilt |
| Passwords, addresses, cards | Same files and scripts; the key protected by Windows (DPAPI) through the existing `VaultKeyBackend`. Windows Hello replaces Touch ID | Same |
| Contacts "Me" card autofill | No equal; saved addresses do this | Differs |
| Passkeys | Windows Hello, built in | Same |
| Chrome extensions | Run natively. The layer adds popups, side panels, `tabs`, `action`, `tabGroups`, `bookmarks` and `downloads` on Tuff's own data. Most WebKit fixes aren't needed | Rebuilt |
| Firefox add-ons | Converted at install: MV3 manifest, background scripts in a hidden page, `browser.*` supplied. Those needing blocking `webRequest` won't fully work | Differs |
| "When clicked" site access | Chromium only grants this for its own toolbar button, so phase 0 has to find a way that stays a real limit, not just a script's promise | At risk |

### Data

| Feature | Windows | |
| --- | --- | --- |
| Firefox Sync, Zen spaces, Send Tab | Same core code | Same |
| iCloud sync | **Not possible as built** (below) | Missing |
| Backup & Restore | Same `.tuffbackup` format, both ways between Mac and Windows; zip code replaces `ditto`, Mac-only settings are skipped | Same |
| Import: Firefox, Zen | Same decryption | Same |
| Import: Chrome, Edge, Brave and others | History, bookmarks and tabs directly. Newer versions lock passwords and cookies to their own app: passwords come from an exported CSV, cookies don't come | Differs |
| Import: Safari | Only from an exported file | Differs |
| Turbo downloads, torrents | Turbo downloads in C#, torrents the same core code; Windows Firewall will ask on first use | Same |
| Updates, stable and nightly | Velopack in place of Flint | Rebuilt |
| Crash reports, analytics | Same rules; analytics gets a platform property | Rebuilt |
| AppleScript, Services menu, Spelling panel | macOS features. Command-line options, Windows' Share dialog and Chromium's spell check | Differs |

### iCloud

Tuff's records use CloudKit's encrypted fields, which Apple's web API [doesn't appear to support](https://developer.apple.com/forums/thread/689463),
and the key for synced passwords is in iCloud Keychain, which Tuff can't read on Windows. Changing this would weaken the encryption for everyone on Apple devices.

There's a way round that already works: with iCloud **and** a Mozilla account on, a Mac passes changes between them. So Windows syncs
through the Mozilla account, and the Mac relays it to the iPhone. Settings → Sync on Windows should say so.

## Keyboard shortcuts

⌘ becomes Ctrl. Two rules, both in the one table the app reads its shortcuts from:

- **Never Ctrl+Alt**: it's AltGr on many keyboards, and types characters. Mac's ⌥⌘ becomes Ctrl+Shift or Alt+Shift.
- Windows' own habits win where they clash.

| Action | Mac | Windows |
| --- | --- | --- |
| Tab 1–9 / space 1–9 | ⌘1–9 / ⌃1–9 | Ctrl+1–9 / Alt+1–9 |
| Next / previous space | ⌥⌘→ ← | Alt+Shift+→ ← |
| Back / forward | ⌘[ ] | Alt+← → |
| History, downloads | ⌘Y, ⌥⌘L | Ctrl+H, Ctrl+J |
| Developer tools | ⌥⌘I | Ctrl+Shift+I, F12 |
| Full screen | ⌃⌘F | F11 |
| Quit | ⌘Q | None; closing the last window quits |

## Build order

Each phase ends with something usable. Sizes compare the phases with each other.

| | Phase | Size | Done when |
| --- | --- | --- | --- |
| 0 | The four tests | M | Engine and core are decided, with results written here |
| 1 | Foundations: `core/`, `shared/WebAssets`, continuous integration, signed installer and updater | L | A signed empty app updates itself; Mac and iPhone tests still pass |
| 2 | A daily browser: window, sidebar, tabs, command bar, history, session, basic settings, `Prompt` | XL | It can be used all day |
| 3 | Shield: blocking, hiding, scriptlets, page menu, site settings | L | YouTube is clean; page loads within 5% of the bare engine |
| 4 | Spaces, profiles, folders, split view, Peek, horizontal tabs, Incognito, themes | XL | Same layouts as the Mac |
| 5 | Passwords, cards, import, Firefox Sync, backup | L | A Mac's backup restores, and both stay in sync |
| 6 | Extensions: store installs, popups, side panels, native messaging, updates | XL | The phase 0 extensions, plus the 20 most used, pass a checklist |
| | **Public beta** | | |
| 7 | Downloads, torrents, bookmarks page, web apps | L | |
| 8 | Viewers: PDF, images, screenshots, reader, translate, speech, media player | XL | |
| 9 | Parity check: every menu command, setting and row above; accessibility, touch, high contrast, multiple monitors | L | Every row is done or listed as a known difference |
| | **1.0** | | |

2 comes before 3–8. After it, 3, 4 and 5 don't depend on each other.

## Building, testing, shipping

- **Continuous integration** builds and tests on GitHub's Windows runners for x64 and ARM64, which are free for public repos.
- **A real Windows 11 PC is also needed**: for graphics speed, touchpads, Windows Hello, DRM, HDR and microphones. Neither CI nor a virtual
  machine can judge those.
- The app gets the Mac's `TUFF_DEBUG_SCRIPT` and `TUFF_DATA_DIR`, so agents can drive it and take screenshots, and `scripts/perf` is ported.
- **Performance targets:** the installer under 60 MB, a window within 1 s on a mid-range laptop, memory within 10% of Edge with the same tabs.
- **Signing:** [Azure Artifact Signing](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/code-signing-options), about US$10 a
  month, open to individuals in Canada and the US. New files may show a SmartScreen warning until downloads build a reputation; a certificate can't skip that.
- **Releases:** one version number and tag for Mac and Windows, both files on one release. Check first that Flint on the Mac picks
  its own file when a Windows one is beside it.
- The website needs a Windows download, system detection, and copy that no longer says "for your Mac".

## Decisions needed

1. **A Windows PC.** Phase 0 can't be finished without one.
2. **iCloud.** Is syncing through a Mozilla account, relayed by a Mac, enough? *Recommended: yes.*
3. **The bar for phase 0.** If Google sign-in or a DRM site fails on WebView2, move to CEF or accept the gap? *Recommended: move for
   Google sign-in, accept a single DRM site.*
4. **Windows 10.** *Recommended: no.* Microsoft ended support in October 2025, and it has no Mica.
