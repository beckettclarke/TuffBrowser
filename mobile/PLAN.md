# Tuff for iPhone and iPad: plan

One app, iPhone and iPad, iOS/iPadOS 26 and later. The iPhone layout is made for one hand; the
iPad layout is close to the desktop app. Distributed through TestFlight first, the App Store later.

AI features (Agent find, summaries) are left out on purpose: they'll be designed together with the
desktop app. Until then the Agent find chip says *Coming soon*.

## Project

- `mobile/`: one universal app target, set up with XcodeGen like `desktop/`.
- Extensions shipped with it: AutoFill credential provider, "Open in Tuff" share action, widgets,
  Shortcuts actions (open URL, search, open incognito), a Control Center / Action button control.
- `shared/TuffKit/`: code both apps compile, moved out of `desktop/` (sync, passwords, content
  blocker, privacy features, public suffixes, bangs, search suggestions, calculator, data files).
  Nothing in it may use AppKit, UIKit or a type that lives only in one app; `make shared-check`
  type-checks it on its own for iOS and macOS.

## Layout

- Chosen by window width, not by device: a narrow window gets the iPhone layout, a wide one the
  iPad layout (so an iPad in a narrow Stage Manager window looks like the iPhone app).

## iPhone (narrow) layout

- Opening the app goes straight to the search sheet with the keyboard up.
- Bottom bar: tab-stack thumbnail · the site's address (or **+**) · **^**. It shrinks to the address
  while scrolling down.
- Gestures: edge swipe back/forward, swipe along the bar to switch tabs, swipe up on the bar for the
  tab view, pull down to reload.
- Search sheet:
  - Chips: the chosen search engine · Google AI Mode · Agent find (*Coming soon*).
  - Field with a mic and an incognito button. Incognito switches the whole app to a separate set of
    private tabs (dark look) until it's turned off.
  - Quick-access row: the current space's favourites.
  - Suggestions: typed part in grey, the rest bold; from the search engine, history, open tabs and
    bookmarks. Bangs work.
- Page menu (**^**):
  - Back / forward, title, lock (site info), reload.
  - Find, Reader, Translate, Pin, Share, Bookmark. Pin asks: pin the tab to the space, or add the site
    to quick access.
  - Desktop site, zoom − / +.
  - Adblock and Block Trackers switches, for this site only (app-wide ones are in Settings).
- Tab view: the iPhone's own tabs as a row of overlapping cards, apart from the desktop's, over
  the iPhone's own pinned tabs, which are apart from the desktop's too. At the bottom, those
  first, then the spaces, incognito last. A space, or swiping up, opens the desktop's sidebar: favourites,
  pinned tabs in their folders, and the tabs open in the space. Each space belongs to a profile.
- Old unpinned tabs archive themselves, on a mobile-only setting with a shorter default than desktop.
- Long-press on a link or image: the native iOS menu with a preview.

## iPad (wide) layout

- Collapsible sidebar or horizontal tabs, switched like desktop; spaces, pinned tabs, folders,
  favourites. The horizontal layout has the bookmarks bar.
- Command bar on ⌘T / ⌘L; desktop's keyboard shortcuts with the same default keys.
- Split view: drag a tab to the left or right edge, "Open in Split View" in the menus, or the shortcut.
- Right-click with a trackpad or mouse: iOS's own menu with Tuff's items (desktop's card needs private WebKit API).

## Look

- Styles: Liquid Glass (desktop's Glass and Vibrancy; tinted by the space's colour), Solid, Seamless
  (bars take the page's header colour, from WebKit's public `themeColor` / `underPageBackgroundColor`).
- Appearance light / dark / match tint, loading backdrop.
- Every dialog is an iOS version of `Prompt`: no native alerts (see CLAUDE.md).

## Engine and privacy

- `WKWebView`. Each profile has its own `WKWebsiteDataStore(forIdentifier:)`; incognito uses a
  non-persistent store.
- The desktop's filter lists, generic hiding and uBO Lite scriptlets, under the same page-cost rules.
- Public WebKit API only: external TestFlight review rejects private SPI, which desktop uses.
- Apply for the default-browser entitlement (`com.apple.developer.web-browser`).

## Downloads (desktop-style, no torrents)

- `tuff://downloads` page, multi-connection downloads (`HTTPTransfer`), resume across launches.
- iOS stops the app's own connections when it's suspended: a download hands over to a background
  `URLSession` then, and back to multi-connection when the app returns. Files go to Tuff's folder in
  the Files app.

## Passwords

- Same sealed format as desktop, in the App Group container the AutoFill extension shares, with its
  key in the Keychain (shared access group; fine on iOS, where the app is properly signed).
- Pages are filled by the same script as desktop; iOS's own suggestions (iCloud, 1Password) still
  show above the keyboard.

## Sync, first launch, settings

- iCloud, a Mozilla account (Firefox, Zen), or both: bookmarks, history, passwords, open tabs, spaces, Send Tab.
- First launch: welcome (theme, search engine, ad blocking) → Sync sign-in → offer to become the
  default browser.
- Settings: a shorter iOS-style list.
- Bookmarks: `tuff://bookmarks` page, search results, a Bookmark action, the iPad bookmarks bar.

## Build order

Done so far: 1–10 and 12, but for the right-click card: WebKit has no public way to put another menu in place of its own, so
the iPad shows WebKit's with Tuff's items added. Left: the default-browser entitlement (requested from
Apple with its form; then add it to `project.yml`, and the offer to the welcome screens) and 11 (`make mobile-testflight`,
once Xcode is signed in to the Apple account and the app exists in App Store Connect).

1. `shared/TuffKit`: move the shared code out of desktop, desktop unchanged, tests passing.
2. iPhone basics: one tab, bottom bar, gestures, search sheet, page menu, history, session restore.
3. Tabs: tab view, spaces, pins and favourites, profiles, incognito, auto-archive.
4. Privacy: content blocker, trackers, per-site switches, site info.
5. Look: styles, themes, `Prompt`, Settings, welcome.
6. Wide layout: sidebar or tab bar, command bar, shortcuts, split view, right-click card.
7. Passwords and the AutoFill extension.
8. Sync: iCloud and Firefox Sync.
9. Downloads and bookmarks pages.
10. Reader, Translate, share action, widgets, Shortcuts, Control Center control.
11. TestFlight (needs a paid Apple Developer membership; external betas are reviewed).
12. Chrome, Edge and Firefox extensions, on WebKit's public API with the desktop's shim. Tried with Tampermonkey, Violentmonkey, Bitwarden, Dark
    Reader (both stores'), Stylus, uBlock Origin and Lite, SponsorBlock, Return YouTube Dislike, LanguageTool, Grammarly, Immersive Translate,
    Google Translate and Sider. Extensions that browse for you
    (`chrome.debugger`) work while Tuff is open: checked with Puppeteer, and Claude's opens. Not possible: blocking requests from an extension's own code (uBlock Origin's way), and talking to other apps.
