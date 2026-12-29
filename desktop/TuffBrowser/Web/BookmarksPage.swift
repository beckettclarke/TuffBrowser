import AppKit
import WebKit

/// The page at tuff://bookmarks (Bookmarks → Show All Bookmarks): every bookmark of the window's
/// profile in its folders, with search, recently added, drag to reorder or file away, rename,
/// delete with Undo, and new folders. It is the only place to tidy bookmarks in the vertical
/// layout, which has no bookmarks bar. Its requests (`bm.*`) come through `InternalPageHandler`;
/// every change goes through `BookmarkStore`, so the bar, the menu and sync see it too.
enum BookmarksPage {
    static func html() -> String {
        startObserving()
        let accent = BrowserState.active.baseTint.derivedAccent.hexString
        // Shortcuts are the user's (or none), never written in as text.
        let keys = [
            "bookmark": MenuShortcuts.keys(#selector(AppDelegate.bookmarkPage(_:))),
        ].compactMapValues { $0 }
        let json = (try? JSONSerialization.data(withJSONObject: keys)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return template
            .replacingOccurrences(of: "__ACCENT__", with: accent)
            .replacingOccurrences(of: "__KEYS__", with: json.replacingOccurrences(of: "</", with: "<\\/"))
    }

    // MARK: Requests

    /// What was last deleted from the page, for its Undo.
    private static var deleted: [(bookmark: Bookmark, folder: UUID?, index: Int, profile: UUID)] = []

    static func handle(_ command: String, _ body: [String: Any], browser: BrowserState?, reply: @escaping (Any?, String?) -> Void) {
        // An Incognito window's page shows the main window's bookmarks, as its bar does.
        let state = browser ?? BrowserState.shared
        guard let profile = state.bookmarksProfileID else {
            reply(nil, "Bookmarks aren’t ready yet.")
            return
        }
        let store = BookmarkStore.shared
        let id = (body["id"] as? String).flatMap(UUID.init(uuidString:))
        let target = id.flatMap { store.bookmark(withID: $0, profile: profile) }

        switch command {
        case "bm.tree":
            reply([
                "items": store.items(for: profile).map(json),
                "canUndo": deleted.last?.profile == profile,
            ], nil)

        case "bm.open":
            // Only addresses the page can't link to safely come here (a bookmarklet), so they
            // run in a new tab, never in this page.
            guard let target, !target.isFolder else { return reply(false, nil) }
            state.open(target, inNewTab: true)
            reply(true, nil)

        case "bm.openAll":
            guard let target, target.isFolder else { return reply(false, nil) }
            state.openAll(in: target)
            reply(true, nil)

        case "bm.edit":
            guard let target else { return reply(false, nil) }
            Task { @MainActor in
                await state.edit(target)
                reply(true, nil)
            }

        case "bm.delete":
            guard let target, let place = store.location(of: target.id, profile: profile) else { return reply(false, nil) }
            Task { @MainActor in
                // A folder with pages in it asks first.
                await state.delete(target)
                let gone = store.bookmark(withID: target.id, profile: profile) == nil
                if gone { deleted.append((target, place.folder, place.index, profile)); trimDeleted() }
                reply(gone, nil)
            }

        case "bm.undo":
            guard let last = deleted.last, last.profile == profile else { return reply(false, nil) }
            deleted.removeLast()
            // Its folder may have gone since; then it goes back on the bar.
            let folder = last.folder.flatMap { store.bookmark(withID: $0, profile: profile)?.isFolder == true ? $0 : nil }
            store.restore(last.bookmark, into: folder, at: folder == last.folder ? last.index : Int.max, profile: profile)
            reply(last.bookmark.id.uuidString, nil)

        case "bm.move":
            guard let target else { return reply(false, nil) }
            let folder = (body["folder"] as? String).flatMap(UUID.init(uuidString:))
            let index = (body["index"] as? NSNumber)?.intValue
            store.move(target.id, into: folder, at: index, profile: profile)
            reply(true, nil)

        case "bm.newFolder":
            let parent = (body["folder"] as? String).flatMap(UUID.init(uuidString:))
            Task { @MainActor in
                await state.addBookmarkFolder(into: parent)
                reply(true, nil)
            }

        case "bm.importFile":
            AppDelegate.shared?.importBookmarksFile(nil)
            reply(true, nil)

        case "bm.exportFile":
            AppDelegate.shared?.exportBookmarksFile(nil)
            reply(true, nil)

        case "bm.importBrowser":
            AppDelegate.shared?.showSettings(tab: .importData)
            reply(true, nil)

        case "bm.bookmarksBar":
            state.toggleBookmarksBar()
            reply(state.bookmarksBarShowing, nil)

        default:
            reply(nil, "Unknown command")
        }
    }

    private static func trimDeleted() {
        if deleted.count > 20 { deleted.removeFirst(deleted.count - 20) }
    }

    private static func json(_ bookmark: Bookmark) -> [String: Any] {
        var item: [String: Any] = ["id": bookmark.id.uuidString, "title": bookmark.displayTitle]
        if let added = bookmark.dateAdded { item["added"] = added.timeIntervalSince1970 * 1000 }
        if bookmark.isSeparator {
            item["sep"] = true
        } else if bookmark.isFolder {
            item["folder"] = true
            item["children"] = bookmark.children.map(json)
        } else if let url = bookmark.url {
            item["url"] = url.absoluteString
            item["host"] = url.displayHost
            item["iconHost"] = url.host(percentEncoded: false)?.lowercased() ?? ""
            // Pages the page may link to; anything else (a bookmarklet) opens through the app.
            item["linkable"] = ["http", "https", "file", "ftp", InternalPage.scheme].contains(url.scheme?.lowercased() ?? "")
        }
        return item
    }

    // MARK: Keeping open pages current

    private static var observing = false

    /// Bookmarks change from the bar, the menu, a card or sync while the page is open: it
    /// fetches them again (it waits a moment itself, so a sync's burst is one fetch).
    private static func startObserving() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: BookmarkStore.didChange, object: nil, queue: .main) { _ in
            for state in BrowserState.all {
                for tab in state.allTabs where InternalPage(url: tab.url) == .bookmarks {
                    tab.webView?.evaluateJavaScript("window.__tuffBookmarksChanged && window.__tuffBookmarksChanged()")
                }
            }
        }
    }

    // MARK: Page

    private static let template = #"""
    <!doctype html>
    <html lang="en"><head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Bookmarks</title>
    <style>
      :root {
        color-scheme: light dark;
        --accent: __ACCENT__;
        --fg: #1d1d1f; --dim: rgba(0,0,0,.52); --faint: rgba(0,0,0,.34);
        --bg: #f6f5f3; --side: #efeeeb; --plate: rgba(0,0,0,.035); --hover: rgba(0,0,0,.055); --line: rgba(0,0,0,.07);
        --field: rgba(0,0,0,.055); --sel: color-mix(in srgb, var(--accent) 20%, transparent);
        --danger: #d93d42; --folder: #5b9bd5; --toast: rgba(30,30,32,.94);
      }
      @media (prefers-color-scheme: dark) {
        :root {
          --fg: #f2f2f4; --dim: rgba(255,255,255,.55); --faint: rgba(255,255,255,.32);
          --bg: #1b1b1e; --side: #161619; --plate: rgba(255,255,255,.04); --hover: rgba(255,255,255,.065); --line: rgba(255,255,255,.075);
          --field: rgba(255,255,255,.07); --sel: color-mix(in srgb, var(--accent) 30%, transparent);
          --danger: #ff6369; --folder: #7ab3e6; --toast: rgba(58,58,62,.96);
        }
      }
      * { box-sizing: border-box; }
      html { background: var(--bg); }
      body { margin: 0; font: 13px -apple-system, system-ui, sans-serif; color: var(--fg); -webkit-font-smoothing: antialiased; }
      button { font: inherit; color: inherit; border: 0; background: none; cursor: default; }
      svg { flex: none; }

      .app { display: grid; grid-template-columns: 248px minmax(0, 1fr); min-height: 100vh; }

      /* Sidebar */
      aside { position: sticky; top: 0; height: 100vh; overflow-y: auto; background: var(--side);
              border-right: .5px solid var(--line); padding: 26px 12px 14px; display: flex; flex-direction: column; gap: 2px; }
      aside::-webkit-scrollbar { width: 0; }
      .brand { display: flex; align-items: center; gap: 9px; font: 650 17px ui-rounded, -apple-system, system-ui;
               padding: 0 10px 16px; letter-spacing: -.01em; }
      .brand .mark { width: 28px; height: 28px; border-radius: 8px; display: grid; place-items: center;
                     background: var(--sel); color: var(--accent); }
      aside h3 { font: 600 10.5px -apple-system, system-ui; letter-spacing: .04em; text-transform: uppercase;
                 color: var(--faint); margin: 16px 10px 5px; }
      .item { display: flex; align-items: center; gap: 7px; width: 100%; height: 30px; padding: 0 10px; border-radius: 8px;
              text-align: left; font-weight: 500; color: var(--fg); transition: background .12s; }
      .item:hover { background: var(--hover); }
      .item.sel { background: var(--sel); }
      .item.drop { outline: 2px solid color-mix(in srgb, var(--accent) 70%, transparent); outline-offset: -2px; }
      .item .ic { width: 16px; height: 16px; display: grid; place-items: center; color: var(--dim); }
      .item.sel .ic { color: var(--accent); }
      .item .label { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      .item .n { color: var(--faint); font-size: 11.5px; font-variant-numeric: tabular-nums; }
      .item .tw { width: 14px; height: 14px; display: grid; place-items: center; color: var(--faint); border-radius: 4px; }
      .item .tw:hover { background: var(--field); color: var(--fg); }
      .item .tw svg { transition: transform .15s; }
      .item .tw.open svg { transform: rotate(90deg); }
      .spacer { flex: 1; min-height: 16px; }
      .foot { border-top: .5px solid var(--line); padding-top: 8px; display: flex; flex-direction: column; gap: 2px; }

      /* Main column */
      main { max-width: 860px; width: 100%; margin: 0 auto; padding: 30px 32px 80px; }
      header { display: flex; align-items: center; gap: 10px; min-height: 36px; margin-bottom: 12px; }
      header .titles { flex: 1; min-width: 0; display: flex; align-items: baseline; gap: 10px; }
      .crumbs { display: flex; align-items: baseline; min-width: 0; gap: 2px; overflow: hidden; }
      .crumbs button { font: 650 24px ui-rounded, -apple-system, system-ui; color: var(--faint); padding: 0 4px; border-radius: 6px;
                       white-space: nowrap; flex: none; max-width: 180px; overflow: hidden; text-overflow: ellipsis; }
      .crumbs button:hover { color: var(--fg); background: var(--field); }
      .crumbs .sepr { color: var(--faint); font: 500 20px -apple-system; flex: none; }
      h1 { font: 650 24px ui-rounded, -apple-system, system-ui; letter-spacing: -.01em; margin: 0; padding: 0 4px;
           overflow: hidden; text-overflow: ellipsis; white-space: nowrap; min-width: 0; }
      .count { color: var(--faint); font-size: 12.5px; white-space: nowrap; }
      .pill { font-weight: 600; font-size: 12px; height: 28px; padding: 0 12px; border-radius: 8px; background: var(--field);
              transition: background .12s, transform .12s; white-space: nowrap; display: inline-flex; align-items: center; gap: 6px; }
      .pill:hover { background: var(--hover); }
      .pill:active { transform: scale(.96); }
      .search { position: sticky; top: 0; z-index: 3; background: var(--bg); padding: 6px 0 12px; }
      .search label { display: flex; align-items: center; gap: 8px; height: 36px; padding: 0 12px; border-radius: 11px;
                      background: var(--field); outline: 2px solid transparent; transition: outline-color .12s; }
      .search label:focus-within { outline-color: color-mix(in srgb, var(--accent) 70%, transparent); }
      .search svg { opacity: .5; }
      .search input { flex: 1; border: 0; outline: 0; background: none; font: 500 14px -apple-system, system-ui; color: inherit; }
      .search kbd { font: 600 11px -apple-system, system-ui; color: var(--faint); border: 1px solid var(--line);
                    border-radius: 5px; padding: 1px 6px; }
      .list { background: var(--plate); border: .5px solid var(--line); border-radius: 13px; padding: 4px; }
      .row { display: grid; grid-template-columns: 18px minmax(0, 1fr) auto 52px; align-items: center; gap: 10px;
             height: 38px; padding: 0 6px 0 12px; border-radius: 9px; color: inherit; text-decoration: none; position: relative; }
      .row:hover, .row.sel { background: var(--hover); }
      .row.sel { outline: 2px solid color-mix(in srgb, var(--accent) 60%, transparent); outline-offset: -2px; }
      .row.dragging { opacity: .35; }
      .row.drop-into { background: var(--sel); }
      .row.drop-before::before, .row.drop-after::after { content: ''; position: absolute; left: 10px; right: 10px; height: 2px;
                                                         border-radius: 1px; background: var(--accent); }
      .row.drop-before::before { top: -1px; }
      .row.drop-after::after { bottom: -1px; }
      .row.sepline { height: 18px; grid-template-columns: minmax(0, 1fr) 52px; }
      .row.sepline .rule { height: 1px; background: var(--line); margin: 0 4px; }
      .icon { width: 16px; height: 16px; border-radius: 4px; object-fit: contain; }
      .letter { width: 16px; height: 16px; border-radius: 4px; display: grid; place-items: center; font: 700 9.5px -apple-system;
                color: #fff; background: color-mix(in srgb, var(--accent) 80%, #777); text-transform: uppercase; }
      .fold { color: var(--folder); display: grid; place-items: center; }
      .title { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-weight: 500; }
      .sub { color: var(--dim); font-size: 12px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; max-width: 260px; }
      .acts { display: flex; gap: 2px; justify-content: flex-end; opacity: 0; }
      .row:hover .acts, .row.sel .acts { opacity: 1; }
      .acts button { width: 22px; height: 22px; padding: 0; border-radius: 6px; display: grid; place-items: center; color: var(--dim); }
      .acts button:hover { background: var(--field); color: var(--fg); }
      .acts button.del:hover { color: var(--danger); }
      mark { background: color-mix(in srgb, var(--accent) 30%, transparent); color: inherit; border-radius: 3px; }
      .empty { text-align: center; padding: 80px 20px; color: var(--dim); }
      .empty h3 { font: 650 17px -apple-system, system-ui; color: var(--fg); margin: 14px 0 6px; }
      .empty p { margin: 0 auto 16px; max-width: 400px; line-height: 1.5; }
      .empty .pill { background: var(--accent); color: #fff; margin: 0 4px; }
      .empty .pill.plain { background: var(--field); color: var(--fg); }
      .empty.drop { outline: 2px dashed color-mix(in srgb, var(--accent) 60%, transparent); outline-offset: -8px; border-radius: 14px; }
      #toast { position: fixed; left: 50%; bottom: 24px; transform: translate(-50%, 20px); opacity: 0; pointer-events: none;
               background: var(--toast); color: #fff; border-radius: 12px; padding: 6px 6px 6px 14px; display: flex; align-items: center; gap: 12px;
               font-weight: 500; box-shadow: 0 6px 24px rgba(0,0,0,.25); transition: opacity .18s, transform .18s; z-index: 10; }
      #toast.show { opacity: 1; transform: translate(-50%, 0); pointer-events: auto; }
      #toast button { height: 26px; padding: 0 12px; border-radius: 7px; background: rgba(255,255,255,.16); color: #fff; font-weight: 600; }
      #toast button:hover { background: rgba(255,255,255,.26); }

      @media (max-width: 760px) {
        .app { grid-template-columns: minmax(0, 1fr); }
        aside { display: none; }
        main { padding: 24px 18px 60px; }
      }
    </style>
    </head>
    <body>
    <div class="app">
      <aside>
        <div class="brand">
          <span class="mark"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3h12a1 1 0 0 1 1 1v17l-7-4.5L5 21V4a1 1 0 0 1 1-1z"/></svg></span>
          Bookmarks
        </div>
        <nav id="places"></nav>
        <h3 id="foldersHeading">Folders</h3>
        <nav id="folders"></nav>
        <div class="spacer"></div>
        <div class="foot">
          <button class="item" id="importBrowser"><span class="ic"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3v12m0 0-4-4m4 4 4-4"/><path d="M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2"/></svg></span><span class="label">Import from Browser…</span></button>
          <button class="item" id="importFile"><span class="ic"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z"/><path d="M14 3v6h6M12 12v6m0 0-3-3m3 3 3-3"/></svg></span><span class="label">Import Bookmarks File…</span></button>
          <button class="item" id="exportFile"><span class="ic"><svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14 3H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z"/><path d="M14 3v6h6M12 18v-6m0 0-3 3m3-3 3 3"/></svg></span><span class="label">Export Bookmarks…</span></button>
        </div>
      </aside>
      <main>
        <header>
          <div class="titles"><div class="crumbs" id="crumbs"></div><span class="count" id="count"></span></div>
          <button class="pill" id="openAll" hidden>Open All</button>
          <button class="pill" id="newFolder"><svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><path d="M12 10.5v5M9.5 13h5"/></svg>New Folder</button>
        </header>
        <div class="search">
          <label>
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="7" cy="7" r="5"/><path d="m11 11 3.5 3.5"/></svg>
            <input id="q" type="search" placeholder="Search bookmarks" autocomplete="off" spellcheck="false" autofocus>
            <kbd>/</kbd>
          </label>
        </div>
        <div id="content"></div>
      </main>
    </div>
    <div id="toast"><span id="toastText"></span><button id="undo">Undo</button></div>
    <script>
    (() => {
      const KEYS = __KEYS__;
      const handler = () => window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuff;
      const wait = (ms) => new Promise((r) => setTimeout(r, ms));
      // Asks the app, retrying a few times: right after launch the app can still be busy.
      async function send(cmd, args = {}, tries = 5) {
        for (let i = 0; ; i++) {
          try {
            const h = handler();
            if (!h) throw new Error('Tuff isn’t answering.');
            return await h.postMessage({ cmd, ...args });
          } catch (e) {
            if (i >= tries) throw e;
            await wait(150 * (i + 1));
          }
        }
      }
      const $ = (id) => document.getElementById(id);
      const content = $('content'), q = $('q'), count = $('count');
      const RECENT = 'recent', RECENT_LIMIT = 60;

      let tree = [], byId = new Map(), parentOf = new Map(), loaded = false;
      // Where the page is: null for every bookmark (the bar), a folder's id, or RECENT. Kept in
      // the address's #fragment, so Back goes up a folder and the tab reopens where it was.
      let place = null, query = '', sel = -1, dragging = null;
      const expanded = new Set(JSON.parse(sessionStorage.getItem('expanded') || '[]'));

      const svg = (path, size = 15) => `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${path}</svg>`;
      const icons = {
        all: '<path d="M6 3h12a1 1 0 0 1 1 1v17l-7-4.5L5 21V4a1 1 0 0 1 1-1z"/>',
        recent: '<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/>',
        folder: '<path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/>',
        chevron: '<path d="m9 6 6 6-6 6"/>',
        edit: '<path d="M4 20h4L19 9l-4-4L4 16z"/><path d="m13.5 6.5 4 4"/>',
        del: '<path d="M6 6l12 12M18 6 6 18"/>',
      };

      function el(tag, cls, text) {
        const e = document.createElement(tag);
        if (cls) e.className = cls;
        if (text != null) e.textContent = text;
        return e;
      }

      function favicon(host) {
        const letter = (host || '?').replace(/^www\./, '').charAt(0);
        if (!host) return el('span', 'letter', letter);
        const img = el('img', 'icon');
        img.alt = '';
        img.loading = 'lazy';
        img.onerror = () => img.replaceWith(el('span', 'letter', letter));
        img.src = 'tuff://favicon?host=' + encodeURIComponent(host);
        return img;
      }

      // Highlights the words being searched for, without ever putting a bookmark's text into HTML.
      function highlight(target, text) {
        const words = query.toLowerCase().split(/\s+/).filter(Boolean);
        if (!words.length) { target.textContent = text; return; }
        const lower = text.toLowerCase();
        const marks = new Array(text.length).fill(false);
        for (const w of words) {
          let i = lower.indexOf(w);
          while (i !== -1) { for (let k = i; k < i + w.length; k++) marks[k] = true; i = lower.indexOf(w, i + w.length); }
        }
        let i = 0;
        while (i < text.length) {
          let j = i;
          while (j < text.length && marks[j] === marks[i]) j++;
          const part = text.slice(i, j);
          target.append(marks[i] ? el('mark', null, part) : document.createTextNode(part));
          i = j;
        }
      }

      // MARK: The tree

      function index(list, parent) {
        for (const b of list) {
          byId.set(b.id, b); parentOf.set(b.id, parent);
          if (b.folder) index(b.children, b.id);
        }
      }
      const pagesIn = (list) => list.reduce((n, b) => n + (b.folder ? pagesIn(b.children) : (b.sep ? 0 : 1)), 0);
      const pages = (list, out = []) => { for (const b of list) { if (b.folder) pages(b.children, out); else if (!b.sep) out.push(b); } return out; };
      const allItems = (list, out = []) => { for (const b of list) { if (!b.sep) out.push(b); if (b.folder) allItems(b.children, out); } return out; };
      function ancestors(id) {
        const out = [];
        for (let p = parentOf.get(id); p; p = parentOf.get(p)) out.unshift(byId.get(p));
        return out;
      }
      const isInside = (id, folder) => { for (let p = folder; p; p = parentOf.get(p)) if (p === id) return true; return false; };
      const childrenOf = (folder) => folder ? (byId.get(folder)?.children || []) : tree;

      async function refresh() {
        let res;
        try { res = await send('bm.tree'); } catch (e) { failed(e); return; }
        tree = res.items; byId = new Map(); parentOf = new Map(); index(tree, null);
        loaded = true;
        if (place && place !== RECENT && !byId.get(place)?.folder) place = null;
        render();
      }
      let pending;
      // The app says bookmarks changed (this page, the bar, a card or sync).
      window.__tuffBookmarksChanged = () => { clearTimeout(pending); pending = setTimeout(refresh, 80); };

      // MARK: Sidebar

      function sideItem(iconHTML, label, n, selected, onclick, depth = 0) {
        const b = el('button', 'item' + (selected ? ' sel' : ''));
        b.style.paddingLeft = (10 + depth * 14) + 'px';
        const ic = el('span', 'ic');
        ic.innerHTML = iconHTML;
        b.append(ic, el('span', 'label', label));
        if (n != null) b.append(el('span', 'n', n.toLocaleString()));
        b.onclick = onclick;
        return b;
      }

      // Lets bookmarks be dropped on a sidebar entry: into that folder (or the bar), at the end.
      function dropTarget(node, folder) {
        node.addEventListener('dragover', (e) => {
          if (!dragging || (folder && isInside(dragging, folder))) return;
          e.preventDefault(); e.dataTransfer.dropEffect = 'move'; node.classList.add('drop');
        });
        node.addEventListener('dragleave', () => node.classList.remove('drop'));
        node.addEventListener('drop', (e) => {
          e.preventDefault(); node.classList.remove('drop');
          if (dragging) move(dragging, folder, null);
        });
      }

      function renderSidebar() {
        const places = $('places');
        places.textContent = '';
        const all = sideItem(svg(icons.all), 'All Bookmarks', pagesIn(tree), place === null && !query, () => go(null));
        dropTarget(all, null);
        places.append(all, sideItem(svg(icons.recent), 'Recently Added', null, place === RECENT && !query, () => go(RECENT)));

        const folders = $('folders');
        folders.textContent = '';
        const open = new Set(expanded);
        if (place && place !== RECENT) ancestors(place).forEach((f) => open.add(f.id));
        const add = (list, depth) => {
          for (const b of list) {
            if (!b.folder) continue;
            const sub = b.children.some((c) => c.folder);
            const item = sideItem(svg(icons.folder), b.title, pagesIn(b.children), place === b.id && !query, () => go(b.id), depth);
            const tw = el('span', 'tw' + (open.has(b.id) ? ' open' : ''));
            if (sub) {
              tw.innerHTML = svg(icons.chevron, 10);
              tw.onclick = (e) => {
                e.stopPropagation();
                const closing = open.has(b.id);
                if (closing) expanded.delete(b.id); else expanded.add(b.id);
                // A folder holding the one on show always stays open: closing it goes up to it.
                if (closing && place && place !== RECENT && place !== b.id && isInside(b.id, place)) go(b.id);
                sessionStorage.setItem('expanded', JSON.stringify([...expanded]));
                renderSidebar();
              };
            }
            item.prepend(tw);
            item.style.paddingLeft = (4 + depth * 14) + 'px';
            dropTarget(item, b.id);
            folders.append(item);
            if (sub && open.has(b.id)) add(b.children, depth + 1);
          }
        };
        add(tree, 0);
        $('foldersHeading').hidden = !folders.children.length;
      }

      // MARK: Header

      function renderHeader(shown) {
        const crumbs = $('crumbs');
        crumbs.textContent = '';
        const openAll = $('openAll');
        if (query) {
          crumbs.append(el('h1', null, 'Search'));
        } else if (place === RECENT) {
          crumbs.append(el('h1', null, 'Recently Added'));
        } else if (place) {
          const root = el('button', null, 'All Bookmarks');
          root.onclick = () => go(null);
          crumbs.append(root);
          for (const f of ancestors(place)) {
            crumbs.append(el('span', 'sepr', '›'));
            const b = el('button', null, f.title);
            b.onclick = () => go(f.id);
            crumbs.append(b);
          }
          crumbs.append(el('span', 'sepr', '›'), el('h1', null, byId.get(place).title));
        } else {
          crumbs.append(el('h1', null, 'All Bookmarks'));
        }
        const n = shown.filter((b) => !b.sep && !b.folder).length, f = shown.filter((b) => b.folder).length;
        const parts = [];
        if (n) parts.push(`${n.toLocaleString()} ${n === 1 ? (query ? 'match' : 'bookmark') : (query ? 'matches' : 'bookmarks')}`);
        if (f) parts.push(`${f.toLocaleString()} ${f === 1 ? 'folder' : 'folders'}`);
        count.textContent = parts.join(' · ');
        const inFolder = place && place !== RECENT && !query;
        openAll.hidden = !inFolder || pagesIn(byId.get(place).children) < 2;
        $('newFolder').hidden = !!query || place === RECENT;
      }

      // MARK: List

      function actions(b) {
        const box = el('span', 'acts');
        const edit = el('button');
        edit.title = b.folder ? 'Rename Folder' : 'Edit Bookmark';
        edit.innerHTML = svg(icons.edit, 13);
        edit.onclick = (e) => { e.preventDefault(); e.stopPropagation(); send('bm.edit', { id: b.id }, 0); };
        const del = el('button', 'del');
        del.title = b.folder ? 'Delete Folder' : (b.sep ? 'Delete Separator' : 'Delete Bookmark');
        del.innerHTML = svg(icons.del, 12);
        del.onclick = (e) => { e.preventDefault(); e.stopPropagation(); remove(b); };
        if (!b.sep) box.append(edit);
        box.append(del);
        return box;
      }

      function folderPath(b) {
        const path = ancestors(b.id).map((f) => f.title);
        return path.length ? path.join(' › ') : '';
      }

      function row(b, ordered) {
        let r;
        if (b.sep) {
          r = el('div', 'row sepline');
          r.append(el('span', 'rule'), actions(b));
        } else if (b.folder) {
          r = el('a', 'row');
          r.href = '#' + b.id;
          r.title = b.title;
          const ic = el('span', 'fold'); ic.innerHTML = svg(icons.folder, 16);
          const title = el('span', 'title'); highlight(title, b.title);
          const n = pagesIn(b.children);
          r.append(ic, title, el('span', 'sub', query ? folderPath(b) : (n ? `${n.toLocaleString()} ${n === 1 ? 'bookmark' : 'bookmarks'}` : 'Empty')), actions(b));
          r.onclick = (e) => { if (e.metaKey || e.shiftKey) return; e.preventDefault(); go(b.id); };
        } else {
          r = el('a', 'row');
          r.title = b.title + '\n' + b.url;
          if (b.linkable) r.href = b.url;
          else r.onclick = (e) => { e.preventDefault(); send('bm.open', { id: b.id }, 0); };
          const title = el('span', 'title'); highlight(title, b.title);
          const sub = el('span', 'sub');
          highlight(sub, query || place === RECENT ? [b.host, folderPath(b)].filter(Boolean).join(' · ') : b.host);
          r.append(favicon(b.iconHost || b.host), title, sub, actions(b));
        }
        r._item = b;
        r.draggable = true;
        r.addEventListener('dragstart', (e) => {
          dragging = b.id;
          e.dataTransfer.effectAllowed = 'move';
          e.dataTransfer.setData('text/plain', b.url || b.title);
          if (b.url && b.linkable) e.dataTransfer.setData('text/uri-list', b.url);
          setTimeout(() => r.classList.add('dragging'));
        });
        r.addEventListener('dragend', () => { dragging = null; r.classList.remove('dragging'); clearDrop(); });
        if (ordered) {
          r.addEventListener('dragover', (e) => {
            if (!dragging || dragging === b.id) return;
            const zone = dropZone(r, b, e);
            if (!zone) return;
            e.preventDefault(); e.dataTransfer.dropEffect = 'move';
            clearDrop(); r.classList.add('drop-' + zone);
          });
          r.addEventListener('dragleave', () => r.classList.remove('drop-before', 'drop-after', 'drop-into'));
          r.addEventListener('drop', (e) => {
            e.preventDefault();
            const zone = dropZone(r, b, e);
            clearDrop();
            if (!dragging || !zone) return;
            if (zone === 'into') { move(dragging, b.id, null); return; }
            const list = childrenOf(place);
            let at = list.findIndex((x) => x.id === b.id) + (zone === 'after' ? 1 : 0);
            const from = list.findIndex((x) => x.id === dragging);
            // The app counts the place with the bookmark already taken out.
            if (from !== -1 && from < at) at -= 1;
            move(dragging, place, at);
          });
        }
        return r;
      }

      // Above or below a row; the middle of a folder's row drops into it.
      function dropZone(r, b, e) {
        const box = r.getBoundingClientRect();
        const y = (e.clientY - box.top) / box.height;
        if (b.folder && y > .28 && y < .72) return isInside(dragging, b.id) ? null : 'into';
        return y < .5 ? 'before' : 'after';
      }
      const clearDrop = () => document.querySelectorAll('.drop-before, .drop-after, .drop-into, .drop').forEach((n) => n.classList.remove('drop-before', 'drop-after', 'drop-into', 'drop'));

      function shownItems() {
        if (query) {
          const words = query.toLowerCase().split(/\s+/).filter(Boolean);
          return allItems(tree).filter((b) => {
            const text = (b.title + ' ' + (b.url || '')).toLowerCase();
            return words.every((w) => text.includes(w));
          }).sort((a, b) => (b.folder ? 1 : 0) - (a.folder ? 1 : 0));
        }
        if (place === RECENT) {
          return pages(tree).filter((b) => b.added).sort((a, b) => b.added - a.added).slice(0, RECENT_LIMIT);
        }
        return childrenOf(place);
      }

      // Keep the rows in display order so a key press only touches the old and new selection.
      let rows = [];
      function render() {
        if (!loaded) return;
        renderSidebar();
        const shown = shownItems();
        renderHeader(shown);
        content.textContent = '';
        const ordered = !query && place !== RECENT;
        rows = shown.map((b) => row(b, ordered));
        sel = Math.min(sel, shown.length - 1);
        if (!shown.length) { empty(); return; }
        const list = el('div', 'list');
        rows.forEach((r) => list.append(r));
        content.append(list);
        rows[sel]?.classList.add('sel');
      }

      function empty() {
        const box = el('div', 'empty');
        box.innerHTML = svg(icons.all, 44).replace('<svg ', '<svg opacity=".45" ');
        const button = (label, action, plain) => { const b = el('button', 'pill' + (plain ? ' plain' : ''), label); b.onclick = action; box.append(b); };
        const bookmarkHint = KEYS.bookmark ? ` with ${KEYS.bookmark}` : '';
        if (query) {
          box.append(el('h3', null, 'No matches'), el('p', null, `No bookmark matches “${query}”.`));
        } else if (place === RECENT) {
          box.append(el('h3', null, 'Nothing added lately'), el('p', null, `Pages you bookmark${bookmarkHint} show up here, newest first.`));
        } else if (place) {
          box.append(el('h3', null, 'This folder is empty'), el('p', null, 'Drag bookmarks here to file them away.'));
          dropTarget(box, place);
        } else {
          box.append(el('h3', null, 'No bookmarks yet'), el('p', null, `Bookmark a page${bookmarkHint} to keep it for later. Coming from another browser? Bring your bookmarks with you.`));
          button('Import from Another Browser…', () => send('bm.importBrowser'));
          button('Import Bookmarks File…', () => send('bm.importFile'), true);
        }
        content.append(box);
      }

      function failed(error) {
        rows = [];
        content.textContent = '';
        const box = el('div', 'empty');
        box.append(el('h3', null, 'Couldn’t load your bookmarks'), el('p', null, String(error && error.message || error)));
        const b = el('button', 'pill', 'Try Again'); b.onclick = refresh;
        box.append(b);
        content.append(box);
      }

      // MARK: Changes

      async function move(id, folder, at) {
        if (folder && isInside(id, folder)) return;
        await send('bm.move', { id, folder, index: at }, 0);
        refresh();
      }

      let toastTimer;
      function toast(text, undoable) {
        $('toastText').textContent = text;
        $('undo').hidden = !undoable;
        $('toast').classList.add('show');
        clearTimeout(toastTimer);
        toastTimer = setTimeout(() => $('toast').classList.remove('show'), 6000);
      }
      $('undo').onclick = async () => {
        $('toast').classList.remove('show');
        try { await send('bm.undo', {}, 0); } catch {}
        refresh();
      };

      async function remove(b) {
        let gone = false;
        try { gone = await send('bm.delete', { id: b.id }, 0); } catch {}
        if (!gone) return;
        toast(b.folder ? `Deleted “${b.title}”` : (b.sep ? 'Deleted separator' : 'Deleted bookmark'), true);
        refresh();
      }

      $('newFolder').onclick = () => send('bm.newFolder', { folder: place && place !== RECENT ? place : null }, 0).then(refresh);
      $('openAll').onclick = () => send('bm.openAll', { id: place }, 0);
      $('importBrowser').onclick = () => send('bm.importBrowser');
      $('importFile').onclick = () => send('bm.importFile');
      $('exportFile').onclick = () => send('bm.exportFile');

      // MARK: Navigation

      function go(next) {
        const hash = next ? '#' + next : '';
        if (query) { q.value = ''; query = ''; }
        if (location.hash !== hash) location.hash = hash || '#';
        else { sel = -1; render(); }
        scrollTo({ top: 0 });
      }
      function readHash() {
        const id = decodeURIComponent(location.hash.slice(1));
        place = id === RECENT ? RECENT : (id || null);
        if (loaded && place && place !== RECENT && !byId.get(place)?.folder) place = null;
      }
      addEventListener('hashchange', () => { readHash(); sel = -1; render(); });

      let timer;
      q.addEventListener('input', () => {
        clearTimeout(timer);
        timer = setTimeout(() => { query = q.value.trim(); sel = -1; render(); }, 100);
      });

      // Keyboard: / to search, ↑ ↓ to move, ↩ to open, ← to go up a folder, ⌫ to delete.
      function select(i) {
        const next = Math.max(-1, Math.min(i, rows.length - 1));
        const target = rows[next];
        // The highlight doesn't change the row's size. Check visibility before changing
        // styles so WebKit needn't lay out the list just to scroll an already visible row.
        if (target) {
          const box = target.getBoundingClientRect();
          if (box.top < 0 || box.bottom > innerHeight || box.left < 0 || box.right > innerWidth) {
            target.scrollIntoView({ block: 'nearest' });
          }
        }
        if (next !== sel) {
          rows[sel]?.classList.remove('sel');
          sel = next;
          target?.classList.add('sel');
        }
      }
      document.addEventListener('keydown', (e) => {
        const inField = document.activeElement === q;
        if (e.key === '/' && !inField) { e.preventDefault(); q.focus(); q.select(); return; }
        if (e.key === 'Escape' && inField) { if (q.value) { q.value = ''; query = ''; render(); } else q.blur(); return; }
        if (e.key === 'ArrowDown') { e.preventDefault(); if (inField) q.blur(); select(sel + 1); return; }
        if (e.key === 'ArrowUp') { e.preventDefault(); if (sel <= 0) { select(-1); q.focus(); } else select(sel - 1); return; }
        if (inField) return;
        if (e.key === 'ArrowLeft' && place && place !== RECENT) { e.preventDefault(); go(parentOf.get(place) || null); return; }
        const selected = rows[sel];
        if (!selected) return;
        const item = selected._item;
        if (e.key === 'Enter') {
          e.preventDefault();
          if (item.folder) go(item.id); else if (!item.sep) selected.click();
        }
        if (e.key === 'ArrowRight' && item.folder) { e.preventDefault(); go(item.id); }
        if (e.key === 'Backspace' || e.key === 'Delete') { e.preventDefault(); remove(item); }
      });

      // Coming back to the tab shows what changed meanwhile.
      addEventListener('pageshow', (e) => { if (e.persisted) refresh(); });
      document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh(); });

      readHash();
      refresh();
    })();
    </script>
    </body></html>
    """#
}
