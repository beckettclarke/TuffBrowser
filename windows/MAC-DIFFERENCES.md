# What Tuff for Windows lacks, or does differently, compared with the Mac app

> Historical notes for the former C# implementation. See [README.md](README.md) for the Rust app, current build instructions and known gaps.

Written 24 December 2026 from reading both apps' code, and since then the running checklist for closing the gaps. Items marked † were absences inferred from finding no code for them.
[PLAN.md](PLAN.md) has the goal: full parity, and why some things differ on purpose.

- `[ ]` still missing
- `[x]` done
- `[~]` different on purpose or not possible, with the reason

## 0. Found in the second comparison

From comparing both apps' code again on 24 December 2026, after sections 1 to 5 were closed. The first four, which could lose people's work or sign
them out, were closed on 29 December 2026 on a Mac. They compile, the model's tests pass, and the app starts and gets through its tour in CI on x64 and
ARM. The tour doesn't go through those fixes, though, and **nobody has tried them by hand on a PC** (see "Couldn't be tested here").

### Can lose work or sign-ins

- [x] **Typed text:** a tab with text typed in it that nobody sent is left alone when Tuff unloads or archives idle tabs, by "Unload Background Tabs"
  and by Close Duplicate Tabs. One with only a changed text editor (Google Docs always has one) may be unloaded after two hours, as on the Mac.
- [x] **Back and Forward after unloading or a restart:** `TabHistory` keeps each tab's list, in the session too. WebView2 can't be given a list, so going
  back to a page from before loads its address again: its scroll position and what was in its forms are gone.
- [x] **Session cookies:** kept with "Reopen tabs" on, locked with the user's Windows account (`Services/SessionCookies.cs`), and put back before a
  profile's first page loads. Web apps' too.
- [x] **Startup recovery and damaged files:** after two starts that ended early, tabs wait and extensions stay off; after three, the session is left alone.
  Tuff says when a file was damaged or couldn't be saved, and never saves over one that it couldn't read.

### Smaller

- [ ] Unloading tabs when memory runs low, when one gets very big, or when too many are loaded. Here there's only the timer.
- [ ] The preview card (picture, title, site) when the pointer rests on a horizontal tab. Here it's only the title.
- [ ] The question that lets an embedded site use its cookies (`requestStorageAccess`).
- [x] "Don’t let this page show more dialogs", from a page's second dialog on.
- [ ] Show Certificate on the certificate warning.
- [ ] Syncing extensions' settings (`storage.sync`): the core's list of what syncs leaves them out.
- [ ] Copy One-Time Code in Settings → Passwords. Filling codes on pages works.
- [ ] A site that has only http, opened with "Upgrade to HTTPS" on, leaves the failed https address behind it in Back.

### macOS only

- [~] Filling from the "Me" card in Contacts: Windows has no equal; saved addresses do this.
- [~] Force-click link previews: they need a Force Touch trackpad. Shift+click opens Peek.

## 0.1 Found in the third comparison

From going through both apps' code once more on 29 December 2026.

### Bugs

Fixed the same day, on a Mac. They compile and the model's tests pass; the scripts that run in pages were also tried in Chrome. **None has run on Windows.**

- [x] **A website could reach into the PDF and picture viewers**, which have the site's own address: read the saved signature, and use what the viewer may
  ask the app to do. The viewer is now kept apart from other pages, signs what it asks for, and gets the signature only when the Sign menu opens. Over plain http it
  can't be kept apart, so PDFs and pictures from there open in the browser's own viewer, on purpose.
- [x] Tuff's shortcut ran even when the page had used the key, such as Ctrl+B in a text editor.
- [x] Changes to a PDF were lost without a question when its folder, space or profile was deleted, or it went to a space of another profile. "Delete Pinned Tab"
  only unloaded a tab with such changes, and moving one to another window closed it.
- [x] Closing a tab never let the page ask "Leave this page?".
- [x] The tabs of a deleted folder couldn't be reopened.
- [x] All but one pane of a split counted as unseen, so they could unload as soon as the split was left. (The Mac's code looks the same.)
- [x] Clear History left the recently closed tabs of other windows.
- [x] Dialogs, sign-ins and permission questions of a tab in the background came up over the tab in front. They now wait for their own.
- [x] A page that kept showing alerts could keep its window from closing.
- [x] When the ad blocker's first download failed, nothing was blocked until Tuff started again. It's now tried again every five minutes.
- [x] An extension closing a window skipped the questions about downloads and unsaved PDFs.
- [x] Idle tabs were only closed in the main window.

Suspected from the code, and to be looked at on a PC before anything is changed:

- [ ] The address bar may complete what's typed in the middle of writing Chinese or Japanese.
- [ ] With "Upgrade to HTTPS" on, a site that takes over 5 seconds to answer is opened over http.
- [ ] An extension set to "When you click it" may restart each time it's let into a site.
- [ ] The session is written on the thread that draws the window, which could stutter with very many tabs.

### Missing

- [ ] The video page: Tuff's controls for a video opened by itself, the filmstrip with frame steps, saving clips, and playing MKV, WebM and FLV files.
- [ ] Web Serial, WebHID, WebUSB, Web Bluetooth, serial ports over Bluetooth and Web MIDI, with Tuff's own card to choose a device and a list of them for each site. What
  WebView2 does with these by itself hasn't been looked at.
- [ ] The `tuff` command that lets other programs use the browser, with its access levels, the card that asks, and the test copy. `Tuff.exe`'s own commands (README.md) do much less.
- [ ] Extensions' side panels that go on working when closed, with a switch for each extension.
- [ ] For extensions that drive pages: a say in which files they upload, `Tuff.waitForSettled`, and traces. Pop-ups aren't reported to extensions as `popup` windows.
- [ ] `chrome.downloads.download` ignores `method`, `headers`, `body`, `saveAs` and `conflictAction`, and `getFileIcon` answers with nothing.
- [ ] Extensions that talk to a program on the PC (native messaging, as 1Password's does): not tried.
- [ ] A link to a file, on a page that asks before it's left, asks although the page would stay.
- [ ] Importing several of a browser's profiles at once, each into its own.
- [ ] Tuff's own Picture in Picture window. Here it's Chromium's.
- [ ] Copy Image Address in the reader, and translations that show as they come in.
- [~] After closing a tab the Mac shows the last one used, Windows the one below. Both have the setting.

## 1. Missing entirely on Windows

### Pages and viewers

- [x] Peek (previewing a link without opening it): Shift+click or "Open Link in Peek"
- [x] PDF viewer: markup, notes, signatures, forms, presentation mode (on pdf.js and pdf-lib; changes are written into the PDF, protected ones stay protected)
- [x] Image viewer, with everything the Mac's has. HEIC, TIFF and JPEG XL pictures download instead: Chromium doesn't show them.
- [x] Saving any page's image as WebP, PNG or JPEG from its right-click menu
- [x] Markdown, JSON and text viewers: the Mac's own pages, also for files on websites. An Office document opens in the app Windows has for it (PLAN.md).
- [ ] Email files (`.eml`): `MailMessage` and `MailRenderer` compile in tuff-core, but `viewer.page` passes text and an email needs its bytes; saving attachments needs an answer to `tuffMail`
- [x] Translation inside the page and on the device: Mozilla's Bergamot models (what Firefox uses), downloaded once per language, in place of Apple's; Google Translate when the user chooses it
- [~] Page summary and "ask about this page": Apple's model on the device has no equal Tuff can use. Windows' own (Copilot+ PCs) is only for packaged apps with an access token from Microsoft, and the Summarizer in WebView2 159 never says whether it can work (tried). The button is hidden
- [x] Speech to text, read on this PC by Whisper (60 MB, downloaded once after asking) rather than Windows' recogniser, which needs Windows' online speech setting and can't be told which microphone to use; the microphones have the same order in settings
- [x] Screenshot editor, also for marking up a picture from the image viewer

### Downloads

- [x] Torrents: the Mac's own engine, in a process of its own that starts only when torrents are used. Everything on the downloads page works: magnet links, torrent files (opened, dropped or downloaded), the add sheet, files, peers, trackers, settings and making torrents. Off until someone says so
- [x] Multi-connection ("turbo") downloads. Tuff takes over from the browser for files of 2 MB and up whose server allows ranges, like the Mac.
- [x] Resuming downloads after Tuff closes, for those same files. The browser itself can't resume the others, so they start over.
- [x] "Open safe files after downloading" and "Clear Finished" in Settings

### App and system

- [x] Installer, updates, and the stable and nightly channels (Velopack; tried installing, updating by a small delta, restarting and uninstalling from a local folder)
- [x] Backup & Restore, including automatic backups (files open on both; Windows' extensions and downloads list only on Windows)
- [x] Installing sites as web apps (Start menu shortcut and taskbar button of its own, in Tuff's process. A site's notifications come under Tuff's name, and Tuff goes on running while an app is open.)
- [x] Welcome screens and What's New. Help › Set Up Tuff… and What’s New in Tuff bring them back. The search engines have a letter where the Mac shows a logo.
- [~] iCloud sync: not possible, Apple gives Windows no way to read the encrypted records or the key (PLAN.md). Windows syncs through a Mozilla account, which a Mac with iCloud on passes along.
- [x] Settings → Sync says so
- [x] Crash reports and anonymous usage statistics, by the Mac's rules. Crashes are read from Windows' own log, said once in a toast at the next start, and listed in Settings › About. Usage counts go to the same project as the Mac's with Windows as the system, and only from an installed copy: never a Debug build, one run from its folder, or one on test data
- [x] AppleScript’s equivalent: `Tuff.exe` takes commands from scripts, also while it runs (windows/README.md)
- [x] Taskbar jump list, the equivalent of the Mac's Dock menu
- [~] A menu bar: PLAN.md chose one menu button, which Alt opens.
- [x] The Window and Help menus' commands in that menu

### Mods

- [x] Link routing (the sending app is the one that started Tuff with the link; Windows can't always say)
- [x] Custom CSS or JavaScript per site. Hidden elements are kept there too now, in the Mac's file
- [x] Media player card in the sidebar
- [x] Custom bangs, bang lookup and the bang list setting. Basic bangs do work.

## 2. Partly there

### Tabs and sidebar

- [x] **Selecting several tabs:** Ctrl and Shift clicks, bulk menu, dragging together, Ctrl+W
- [x] **Tab menu:** as the Mac's
- [x] **Mute:** always in the tab menu
- [x] **Folder menu:** as the Mac's; Delete Folder… (with its tabs) stays beside Ungroup
- [x] **Unified tab area** (one list for all tabs): missing.
- [x] **Horizontal tabs:** folders (menu or sideways), dragging, scrolling or shrinking
- [x] **Split view:** a tab is dropped on the pane it should take, or on another tab
- [x] **Back and Forward:** no history list when the button is held. †
- [x] **Dragging tabs between windows:** the page loads again in the other window, because WebView2 can't move there
- [x] **Switching spaces by swipe:** moves in steps instead of following the fingers.
- [x] **Extra windows:** aren't restored on relaunch; only the main window is. Reopen Closed Window is also missing.

### Command bar

- [x] Can't find Settings pages or individual settings ("settings: passwords").
- [x] No extension keywords.

### Bookmarks and history

- [x] No HTML bookmark export.
- [x] No Bookmarks menu listing the bookmarks.
- [x] The History menu lacks recently visited pages.
- [x] Bookmarklets don't run.

### Page menu and site settings

- [x] No count of blocked requests.
- [x] The site panel covered only camera, microphone, location, notifications and pop-ups. It now also has JavaScript, autoplay, user agent, unloading and Clear Website Data.
- [x] Settings → Websites can only reset a site, not edit each permission.

### Right-click menu on pages

- [x] Peek, image conversion, spelling suggestions (Chromium's) and speech are in the menu; substitutions and Services are macOS features
- [x] The smaller menus: + in the sidebar, the address (Paste and Go in New Tab, Edit Address), the bookmarks bar, its bookmarks and separators.
- [x] A camera or microphone sign on the tab of a page that records, to pause, resume or stop it. Only stopping was there, in the tab's menu.

### Passwords

- [x] No warnings about weak or reused passwords.

### Import

- [~] No direct Safari import: there's no Safari on Windows to read from. The ZIP it exports on a Mac or iPhone works.
- [~] Cookies and passwords from newer Chrome and Edge versions are locked to those browsers (app-bound encryption, made so that no other program can read them), so passwords need a CSV file. Settings says so. Getting around that is what malware does, so Tuff doesn't.

### Extensions

- [x] No Firefox add-ons and no older Manifest V2 extensions. (Converted when added. Left out: blocking web requests, `userScripts`, and Firefox-only tab tools, so tab managers such as Sidebery show an empty panel.)
- [x] No side panels, toolbar badges, extension right-click items or extension shortcuts.
- [x] No "Use In" limits by space or profile, and no site access choices such as "When You Click It". (Changing an extension's access restarts it.)
- [x] No extension details page.
- [x] Extensions can't reach Tuff's own bookmarks, history, downloads or tab groups.
- [x] Updates apply only at the next launch.
- [x] According to PLAN.md, only Dark Reader has been tested. (Now also Vimium, Bitwarden's popup and Tab Session Manager, plus test extensions of my own.)

## 3. Settings missing on Windows

### Settings window

- [x] Search
- [x] The Sync page has fewer options (what’s left out is iCloud’s own, which can’t work here)
- [x] Backup, Mods, Layout and Animations have no pages of their own

### Theme

- [x] Tint picker
- [~] Blur: Windows’ Mica and Acrylic have a fixed blur. The background can be Solid, Mica or Acrylic instead
- [x] Grain
- [x] Sheen
- [x] Sidebar text colour
- [x] Seamless in Incognito
- [x] Reset Theme

### Space colours

- [x] Custom colour picker (Windows has 24 fixed swatches)

### Animations

- [x] Bounce
- [x] Loading colour
- [x] Loading indicator style

### Tabs

- [x] Separate Incognito layout
- [x] New Tab page
- [x] Automatic Picture in Picture
- [x] Sites never unloaded
- [x] Folder style
- [x] Tab overflow

### Profiles

- [x] Same bookmarks in every profile

### Privacy

- [x] Clear history on quit
- [x] Cookie and site data manager
- [x] Remove recent data
- [x] Empty cache

### Websites

- [x] Autoplay
- [x] Remember permissions by default
- [x] Minimum font size
- [~] Zoom text only: Chromium has no such zoom on a PC (`text-size-adjust` does nothing there). Minimum font size covers the need

### Filter rules

- [x] List of rules that couldn't be used, with reasons

### Advanced

- [x] Safari/Chrome/Firefox user agent presets
- [x] Settings import and export
- [x] Reset All Settings

### General

- [x] Native right-click menu (shows WebView2's own)

Usage statistics are in the settings file and do nothing yet.

## 4. Works differently

On purpose, settled in PLAN.md:

- [~] **Engine:** Chromium (WebView2) instead of WebKit.
- [~] **Ad blocking:** uBlock Origin Lite instead of Tuff's own blocker, which makes WebKit rule lists.
- [~] **Dangerous-site warnings:** Microsoft SmartScreen instead of WebKit's.
- [~] **Tracking cookies:** WebView2 can block known trackers, not all cross-site cookies.
- [~] **Password protection:** Windows encryption and Windows Hello instead of the Keychain and Touch ID.
- [~] **Developer tools:** Edge DevTools instead of Web Inspector.
- [~] **Window effects:** Acrylic and Mica instead of macOS blur.
- [~] **Closing the last window** quits, as Windows apps do.
- [~] **Swipe between pages** works on a touchscreen; on the Mac it's two fingers on the trackpad.

Only on Windows: hiding the top bar (View menu, Settings → Layout), and telling websites to be light or dark (Settings → Theme).

To close:

- [x] **Task Manager:** Tuff's own, with the Mac's rows, sorting, filter and actions. Parts of a page from another site have rows of their own, as they have processes of their own here. WebView2 doesn't say which extension a background worker belongs to, so those are "Extensions in the background"; an extension's open pages have its name. CPU is a share of the whole PC, as in Windows' own
- [x] **Seamless background** takes the page header's colour; Windows only removes the border and rounded corners †
- [x] **Download started** opens the downloads list; Windows shows a small message
- [x] **Page right-click menu:** icon rows at the top, as on the Mac
- [x] **Bug:** animation speeds have different names on each platform (`relaxed`/`normal`/`snappy` on the Mac, `slow`/`normal`/`fast` on Windows). A Mac settings file set to `snappy` would load as **Slow** on Windows. It can't happen in normal use yet, because Windows has no settings import.

## 5. Shortcuts that differ

Most shortcuts simply swap ⌘ for Ctrl. These don't, on purpose: Windows' own habits win, and Ctrl+Alt is AltGr, which types characters.

| Action | Mac | Windows |
|---|---|---|
| Bookmark page | ⇧⌘D | Ctrl+D |
| Pin tab | ⌘D | Alt+P |
| Toggle sidebar | ⌘S | Ctrl+B |
| Save page | ⇧⌘S | Ctrl+S |
| Mute tab | ⇧⌘M | Ctrl+M |
| Screenshot | ⇧⌘2 | Ctrl+Shift+S |
| Reader mode | ⌥⌘R | Alt+Shift+R |
| Downloads | ⌥⌘L | Ctrl+J |
| View source | ⌥⌘U | Ctrl+U |
| History | ⌘Y | Ctrl+H |
| Show all bookmarks | ⌥⌘B | Ctrl+Shift+O |
| Duplicate tab | ⌥⌘D | None |
| Picture in Picture | ⌃⌘P | None |
| Copy as Markdown link | ⌥⇧⌘C | None |

- [x] New space is Alt+Shift+S and New folder Alt+Shift+N (the Mac’s ⌃⌘N and ⌥⌘N)

## Check on the Mac

Changes to `shared/`, `core/` or `desktop/` that Windows can't build for the Mac and iPhone. Build and test these there.

**Checked on a Mac on 24 December 2026:** the app builds and its 618 tests pass (TorrentTests among them), so do `core`'s 140. Backups with and without
a password restore both ways: bookmarks, passwords, history, tabs and settings. JSON files draw right; Markdown and text ones have the right contents but
the screen was locked, so nobody has seen them drawn. Still to do by hand: a real magnet link, and adding one Chrome and one Firefox extension.

- `core/Sources/Tuff/Host`: `history.clear` can finish before it answers (`now`), and there's a new `sites.names`. Only the Windows app calls them; `swift build` in `core/` is enough.
- core/Sources/Tuff/Host/BackupHandlers.swift is new (Windows' helper only); a backup made on Windows should open in the Mac app's Settings → Backup & Restore, and one from the Mac in Windows'
- `core/Sources/Tuff/Host/FilterHandlers.swift` (new `filters.problems`) and `SearchHandlers.swift` (new `bangs.find`, `suggests` with each engine): Windows only, `swift build` in `core/` is enough.
- `core/Sources/Tuff/Host/DataHandlers.swift`: new `bookmarks.export`, and `passwords.health` says more. Windows only
- `MarkdownRenderer`, `JSONRenderer` and `TextRenderer` moved to `desktop/TuffBrowser/Web/Viewers` (a folder tuff-core links to), with their Apple-only parts (icons, content types, CFString encodings) in `#if canImport(AppKit)` and `import Security` added. Run `make` once so the project picks up the folder.
- `core/Package.swift` and `ExtensionHandlers.swift` now build the Mac's extension converter files for Windows. The Mac app itself doesn't use either, but its extension files are shared, so add one Chrome and one Firefox extension.
- The torrent engine now builds for Windows too. `Peer.swift`: a magnet link’s torrent that has no pieces yet no longer tells others it has them all (they hung up, so magnets could fail to start: a fix for the Mac and nothing else changes there). `PortMapper.swift`, `TorrentMeta.swift` and `TorrentStorage.swift` have `#if os(Windows)` branches; `PortMapper.localAddress` names a type (`let fd: Int32`). `TorrentTests.swift` has `#if`s around what only the Mac has. Run TorrentTests and add a magnet link.

## Couldn't be tested here

- Everything from 29 December 2026, which was written on a Mac. From the third comparison (section 0.1): opening, marking and signing a PDF from an https site, one from a plain http
  site, and one on the PC; Ctrl+B and Ctrl+U in Google Docs and on an ordinary page; closing one tab and several with something typed in a page that asks before it's left; deleting a folder, a space and
  a profile, and moving a tab to another window, with an unsaved PDF in them; an alert, a sign-in and a permission question from a tab in the background; closing a window and quitting while a page shows
  one alert after another; starting for the first time without a connection and then going online; and the four suspicions listed there.
- From the second comparison: signing in to a site with a session cookie and restarting Tuff; Back
  past a restart, and from the list on a held Back button; ending Tuff in Task Manager twice while it starts; a tab whose page crashes; closing a
  window with an unsaved PDF; typing in a form and leaving the tab for longer than tabs stay loaded; restoring a backup; Ctrl+W, Ctrl+F and recording or removing a shortcut with Settings in front.
- Dragging tabs with a real mouse, between two windows and from Explorer (the tests call the same code with made-up points); stopping the camera and microphone from the tab menu.
- Switching spaces with two fingers on a real touchpad (tested with made-up wheel steps), and clicking the items of the taskbar’s list (the list itself was written and read back).
- Peek: opening it with a real Shift+click on a link (the card, its keys and buttons were tried).
- PDF viewer: marking text by dragging, drawing a signature with a pen, printing on real paper, Export Pages' save dialog, a PDF signed with a certificate.
- Extensions: signing in through an extension (`launchWebAuthFlow`), private windows, updates from the stores, and 1Password's popup.
- Web apps: how the taskbar button, its badge and pinning look on the real taskbar. Only the window, install, links and uninstall were tried.
- The welcome card on a really new profile (test folders never show it by themselves), and its animations
- Speech to text with your own voice (it was tried with a recorded sentence, and with the microphone only as far as opening it), and with a microphone unplugged while it listens
- Torrents: tried here between two copies on this PC, through a password-protected SOCKS proxy, and briefly with Ubuntu's own tracker and server. With `TUFF_TORRENTS_LOCAL` set, so Windows Firewall didn't ask. Still to try by hand: that Firewall question, DHT, UDP trackers, finding people on the same network, the router's port mapping, an HTTP proxy, picking files to open or share, and dropping a torrent file on the downloads page
- Usage statistics: nothing was sent from here, so the first events come from the first installed copy. Look for ones with Windows as their system
- The right-click menus of the bookmarks bar and the address; Task Manager's double-click, right-click menu and restarting an extension. Pausing the camera was tried with Chromium's made-up camera, not a real one.

## Needs the user

- **The first Windows release.** `windows\scripts\installer.ps1 -Version <v> -Notes <file>` makes the files; they go on the GitHub release beside the Mac's. Until one is there, the updater finds nothing. Which version number Windows starts with is also yours to choose (it's 0.1.0).
- **Code signing** (Azure Artifact Signing, about US$10 a month): `installer.ps1 -AzureSign metadata.json`. Without it Windows warns people who open the installer.
- Page summaries, if you want them on Copilot+ PCs: ask Microsoft for access to Windows' language model (a Limited Access Feature); Tuff would also need package identity

## Before a release

- There's no public Windows release, no code signing, and no Windows download on the website.
- The installer is 119 MB; the target is 60 MB (PLAN.md).
- Not gone through yet: signing in to Google, Netflix, the 20 most used extensions, accessibility, touch, high contrast and several monitors.
- Speed and memory haven't been measured against Edge.

## Suggested order

1. **A run on a real PC** of what's first in "Couldn't be tested here".
2. **The first release:** signing, the download on the website, and the checks by hand above.
3. **The smaller gaps in section 0**, starting with unloading when memory runs low and the tab preview cards.
4. **What's missing in section 0.1**, starting with email files and the video page.
