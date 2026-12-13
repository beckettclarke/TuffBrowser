import AppKit
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// Parses CommonMark + GitHub Flavored Markdown and renders it as a styled HTML document for
/// opening `.md` files (local `file://` or remote `http(s)://`) directly in a browser tab.
enum MarkdownRenderer {
    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]

    static let mimeTypes: Set<String> = [
        "text/markdown",
        "text/x-markdown",
        "application/markdown",
        "text/x-gfm",
    ]

    /// Generic types where the file's extension decides whether it is Markdown.
    private static let ambiguousMimeTypes: Set<String> = [
        "",
        "text/plain",
        "application/octet-stream",
        "binary/octet-stream",
        "application/unknown",
    ]

    /// Files larger than this are shown as raw text rather than parsed, so huge files stay responsive.
    static let maxRenderBytes = 10 * 1024 * 1024

    /// Per-image and total budgets when inlining local relative images for a `file://` Markdown document.
    private static let maxLocalImageBytes = 10 * 1024 * 1024
    private static let maxTotalLocalImageBytes = 32 * 1024 * 1024

    /// Content types offered in File → Open File… (`NSOpenPanel`).
    static var contentTypes: [UTType] {
        var types: [UTType] = []
        if let md = UTType("net.daringfireball.markdown") { types.append(md) }
        for ext in ["md", "markdown", "mdown", "mkd"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    /// Tab icon used for local `.md` files (and remote ones that have no site favicon).
    static let favicon: NSImage = {
        let color = NSColor.systemIndigo
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: "Markdown")?
            .withSymbolConfiguration(config) ?? NSImage()
    }()

    static func isMarkdownURL(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// Whether a main-frame response should be rendered as Markdown.
    /// Never hijacks HTML, JSON, XML or media responses that happen to end in `.md`.
    static func isMarkdownResponse(_ response: URLResponse) -> Bool {
        guard let url = response.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "file" || scheme == "http" || scheme == "https" else {
            return false
        }
        let type = response.mimeType?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if mimeTypes.contains(type) { return true }

        // Explicit non-markdown rendered formats (e.g. GitHub blob HTML page ending in .md).
        if type == "text/html" || type == "application/xhtml+xml" || type == "application/json"
            || type == "application/xml" || type == "text/xml" || type.hasPrefix("image/")
            || type.hasPrefix("video/") || type.hasPrefix("audio/") || type == "application/pdf" {
            return false
        }

        if url.isFileURL, isMarkdownURL(url) {
            return true
        }

        guard ambiguousMimeTypes.contains(type) else { return false }
        let candidates = [
            response.url?.pathExtension,
            response.suggestedFilename.map { ($0 as NSString).pathExtension },
        ]
        return candidates.compactMap { $0?.lowercased() }.contains { extensions.contains($0) }
    }

    /// Decodes raw bytes using an optional HTTP charset name, BOM detection, UTF-8, then Latin-1.
    static func decodeText(_ data: Data, textEncodingName: String? = nil) -> String {
        if let name = textEncodingName, !name.isEmpty {
            let cfEnc = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cfEnc != kCFStringEncodingInvalidId {
                let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
                if let decoded = String(data: data, encoding: String.Encoding(rawValue: nsEnc)) {
                    return decoded
                }
            }
        }
        if data.starts(with: [0xFF, 0xFE]), let s = String(data: data, encoding: .utf16LittleEndian) { return s }
        if data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16BigEndian) { return s }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let latin1 = String(data: data, encoding: .isoLatin1) { return latin1 }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Rendered model

    struct Heading: Equatable {
        let id: String
        let level: Int
        let text: String
    }

    struct FrontmatterEntry: Equatable {
        let key: String
        let value: String
    }

    struct RenderedDocument {
        let title: String
        let filename: String
        let bodyHTML: String
        let headings: [Heading]
        let frontmatter: [FrontmatterEntry]
        let wordCount: Int
        let readingMinutes: Int
        let rawMarkdown: String
        let truncatedNotice: String?
    }

    static func parse(_ markdown: String, sourceURL: URL? = nil) -> RenderedDocument {
        var normalized = markdown
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let filename = sourceURL.map {
            let last = $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent
            return last.isEmpty || last == "/" ? ($0.host ?? "Document.md") : last
        } ?? "Document.md"

        let parser = Parser(source: normalized, sourceURL: sourceURL)
        let result = parser.parse()

        let title = result.frontmatter.first(where: { $0.key.lowercased() == "title" })?.value.trimmed.nonEmpty
            ?? result.headings.first(where: { $0.level == 1 })?.text.trimmed.nonEmpty
            ?? filename

        let words = countWords(normalized)
        let minutes = max(1, Int(round(Double(words) / 220.0)))

        return RenderedDocument(
            title: title,
            filename: filename,
            bodyHTML: result.html,
            headings: result.headings,
            frontmatter: result.frontmatter,
            wordCount: words,
            readingMinutes: minutes,
            rawMarkdown: normalized,
            truncatedNotice: nil
        )
    }

    /// Builds a complete standalone HTML page for a Markdown document.
    static func pageHTML(for markdown: String, url: URL, accentHex: String? = nil) -> String {
        let doc: RenderedDocument
        if markdown.utf8.count > maxRenderBytes {
            let filename = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            doc = RenderedDocument(
                title: filename.isEmpty ? "Document.md" : filename,
                filename: filename.isEmpty ? "Document.md" : filename,
                bodyHTML: "<div class=\"md-alert md-alert-warning\"><div class=\"md-alert-title\">Large file</div><p>This file is too large to render as formatted Markdown. Showing raw text instead.</p></div>",
                headings: [],
                frontmatter: [],
                wordCount: 0,
                readingMinutes: 1,
                rawMarkdown: markdown,
                truncatedNotice: "large"
            )
        } else {
            doc = parse(markdown, sourceURL: url)
        }
        return buildPage(doc, url: url, accentHex: accentHex ?? "#3b82f6")
    }

    /// Builds the payload dictionary for live-updating an already-open Markdown page on reload.
    static func updatePayload(for markdown: String, url: URL) -> [String: Any] {
        let doc = parse(markdown, sourceURL: url)
        return [
            "title": doc.title,
            "filename": doc.filename,
            "bodyHTML": doc.bodyHTML,
            "frontmatterHTML": frontmatterHTML(doc.frontmatter),
            "tocHTML": tocHTML(doc.headings),
            "hasTOC": doc.headings.count >= 2,
            "metaText": metaText(for: doc),
            "rawLinesHTML": rawLinesHTML(doc.rawMarkdown),
            "rawMarkdown": doc.rawMarkdown,
        ]
    }

    private static func countWords(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if !inWord { count += 1; inWord = true }
            } else {
                inWord = false
            }
        }
        return count
    }

    private static func metaText(for doc: RenderedDocument) -> String {
        guard doc.wordCount > 0 else { return "" }
        let words = doc.wordCount == 1 ? "1 word" : "\(doc.wordCount.formatted()) words"
        return "\(doc.readingMinutes) min read · \(words)"
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    // MARK: - Page template

    private static func frontmatterHTML(_ entries: [FrontmatterEntry]) -> String {
        guard !entries.isEmpty else { return "" }
        let rows = entries.map { entry in
            "<div class=\"fm-row\"><dt>\(escapeHTML(entry.key))</dt><dd>\(escapeHTML(entry.value))</dd></div>"
        }.joined()
        return "<dl class=\"md-frontmatter\">\(rows)</dl>"
    }

    private static func tocHTML(_ headings: [Heading]) -> String {
        guard headings.count >= 2 else { return "" }
        let minLevel = headings.map(\.level).min() ?? 1
        return headings.map { h in
            let depth = min(3, max(0, h.level - minLevel))
            return "<a class=\"toc-item d\(depth)\" href=\"#\(escapeAttr(h.id))\" data-target=\"\(escapeAttr(h.id))\">\(escapeHTML(h.text))</a>"
        }.joined(separator: "\n")
    }

    private static func rawLinesHTML(_ text: String) -> String {
        text.components(separatedBy: "\n").map { "<span>\(escapeHTML($0))</span>" }.joined()
    }

    private static func buildPage(_ doc: RenderedDocument, url: URL, accentHex: String) -> String {
        let nonce = randomNonce()
        let hasTOC = doc.headings.count >= 2
        let tocMarkup = tocHTML(doc.headings)
        let fmMarkup = frontmatterHTML(doc.frontmatter)
        let rawLines = rawLinesHTML(doc.rawMarkdown)
        let meta = metaText(for: doc)
        let defaultRaw = doc.truncatedNotice != nil
        let rawJSON = jsonStringLiteral(doc.rawMarkdown)
        let csp = "default-src 'none'; img-src https: http: data: blob:; media-src https: http: data: blob:; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'; font-src data:"

        return """
        <!doctype html>
        <html lang="en" data-mode="\(defaultRaw ? "raw" : "rendered")" data-toc="\(hasTOC ? "open" : "none")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="color-scheme" content="light dark">
        <title>\(escapeHTML(doc.title))</title>
        <style>
        \(pageCSS(accentHex: accentHex))
        </style>
        </head>
        <body>
        <header class="md-bar">
          <div class="bar-left">
            <button class="icon-btn" id="tocBtn" title="Toggle Outline"\(hasTOC ? "" : " hidden")>
              <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h16M4 12h10M4 18h14"/></svg>
            </button>
            <span class="file-badge" title="\(escapeAttr(url.isFileURL ? url.path : url.absoluteString))">
              <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/><path d="M8 13h8M8 17h5"/></svg>
              <span id="fileName">\(escapeHTML(doc.filename))</span>
            </span>
            <span class="meta" id="metaText">\(escapeHTML(meta))</span>
          </div>
          <div class="bar-right">
            <div class="seg" role="tablist" aria-label="View mode">
              <button id="modeRendered" role="tab" aria-selected="\(!defaultRaw)">Rendered</button>
              <button id="modeRaw" role="tab" aria-selected="\(defaultRaw)">Raw</button>
            </div>
            <button class="pill" id="copyRaw" title="Copy Markdown">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>
              <span>Copy</span>
            </button>
          </div>
        </header>

        <div class="md-shell">
          <aside class="md-toc" id="tocAside" aria-label="Outline">
            <div class="toc-title">On this page</div>
            <nav id="tocNav">\(tocMarkup)</nav>
          </aside>
          <main class="md-main" id="mdMain" tabindex="-1">
            <article class="md-article" id="renderedView">
              <div id="frontmatterSlot">\(fmMarkup)</div>
              <div id="articleBody">\(doc.bodyHTML)</div>
            </article>
            <div class="md-raw" id="rawView">
              <pre id="rawPre">\(rawLines)</pre>
            </div>
          </main>
        </div>

        <script nonce="\(nonce)">
        (() => {
          let rawSource = \(rawJSON);
          const root = document.documentElement;
          const mdMain = document.getElementById('mdMain');
          const tocBtn = document.getElementById('tocBtn');
          const tocNav = document.getElementById('tocNav');
          const modeRendered = document.getElementById('modeRendered');
          const modeRaw = document.getElementById('modeRaw');
          const copyRaw = document.getElementById('copyRaw');
          const articleBody = document.getElementById('articleBody');
          const frontmatterSlot = document.getElementById('frontmatterSlot');
          const rawPre = document.getElementById('rawPre');
          const fileName = document.getElementById('fileName');
          const metaText = document.getElementById('metaText');

          // Collapse outline automatically on narrower viewports so reading width stays generous.
          if (root.dataset.toc === 'open' && window.innerWidth < 1080) {
            root.dataset.toc = 'closed';
          }

          function setMode(mode) {
            root.dataset.mode = mode;
            modeRendered.setAttribute('aria-selected', mode === 'rendered');
            modeRaw.setAttribute('aria-selected', mode === 'raw');
          }
          modeRendered.addEventListener('click', (e) => { setMode('rendered'); if (e.detail) mdMain.focus({ preventScroll: true }); });
          modeRaw.addEventListener('click', (e) => { setMode('raw'); if (e.detail) mdMain.focus({ preventScroll: true }); });

          tocBtn.addEventListener('click', (e) => {
            if (root.dataset.toc === 'none') return;
            root.dataset.toc = root.dataset.toc === 'open' ? 'closed' : 'open';
            if (e.detail) mdMain.focus({ preventScroll: true });
          });

          async function copyText(text, btn) {
            try {
              await navigator.clipboard.writeText(text);
            } catch {
              const ta = document.createElement('textarea');
              ta.value = text;
              ta.style.position = 'fixed';
              ta.style.opacity = '0';
              document.body.appendChild(ta);
              ta.select();
              document.execCommand('copy');
              ta.remove();
            }
            const label = btn.querySelector('span') || btn;
            const prev = label.textContent;
            label.textContent = 'Copied';
            btn.classList.add('copied');
            clearTimeout(btn._t);
            btn._t = setTimeout(() => { label.textContent = prev; btn.classList.remove('copied'); }, 1400);
          }

          copyRaw.addEventListener('click', () => copyText(rawSource, copyRaw));

          articleBody.addEventListener('click', (e) => {
            const btn = e.target.closest('.code-copy');
            if (!btn) return;
            const code = btn.closest('.code-block')?.querySelector('pre code');
            if (code) copyText(code.textContent || '', btn);
          });

          // Highlight the active section in the outline while scrolling.
          let headingEls = [];
          function refreshHeadingSpy() {
            headingEls = Array.from(articleBody.querySelectorAll('h1[id], h2[id], h3[id], h4[id], h5[id], h6[id]'));
            updateActiveHeading();
          }
          function updateActiveHeading() {
            if (!headingEls.length || root.dataset.mode !== 'rendered') return;
            let active = headingEls[0].id;
            const threshold = mdMain.getBoundingClientRect().top + 50;
            for (const el of headingEls) {
              if (el.getBoundingClientRect().top <= threshold) active = el.id;
              else break;
            }
            for (const a of tocNav.querySelectorAll('a.toc-item')) {
              a.classList.toggle('active', a.dataset.target === active);
            }
          }
          let spyTick = false;
          mdMain.addEventListener('scroll', () => {
            if (spyTick) return;
            spyTick = true;
            requestAnimationFrame(() => { spyTick = false; updateActiveHeading(); });
          }, { passive: true });
          refreshHeadingSpy();
          mdMain.focus({ preventScroll: true });

          // Called by Tuff on ⌘R reload to refresh a local .md file without losing scroll position.
          window.__tuffMarkdownUpdate = (payload) => {
            if (!payload) return;
            if (typeof payload.title === 'string') document.title = payload.title;
            if (typeof payload.filename === 'string') fileName.textContent = payload.filename;
            if (typeof payload.metaText === 'string') metaText.textContent = payload.metaText;
            if (typeof payload.frontmatterHTML === 'string') frontmatterSlot.innerHTML = payload.frontmatterHTML;
            if (typeof payload.bodyHTML === 'string') articleBody.innerHTML = payload.bodyHTML;
            if (typeof payload.rawLinesHTML === 'string') rawPre.innerHTML = payload.rawLinesHTML;
            if (typeof payload.rawMarkdown === 'string') rawSource = payload.rawMarkdown;
            if (typeof payload.tocHTML === 'string') tocNav.innerHTML = payload.tocHTML;
            const hasTOC = !!payload.hasTOC;
            tocBtn.hidden = !hasTOC;
            if (!hasTOC) root.dataset.toc = 'none';
            else if (root.dataset.toc === 'none') root.dataset.toc = window.innerWidth < 1080 ? 'closed' : 'open';
            refreshHeadingSpy();
          };
        })();
        </script>
        </body>
        </html>
        """
    }

    private static func pageCSS(accentHex: String) -> String {
        """
        :root {
          color-scheme: light dark;
          --accent: \(accentHex);
          --bg: #fbfaf8;
          --side: #f4f3ef;
          --fg: #1d1d1f;
          --dim: rgba(29, 29, 31, .58);
          --faint: rgba(29, 29, 31, .38);
          --line: rgba(0, 0, 0, .09);
          --plate: rgba(0, 0, 0, .035);
          --code-bg: #f3f2ee;
          --code-head: rgba(0, 0, 0, .04);
          --link: #0b63ce;
          --hover: rgba(0, 0, 0, .06);
          --tok-kw: #9b2393;
          --tok-str: #c41a16;
          --tok-num: #1c00cf;
          --tok-com: #6c7986;
          --tok-type: #1c6b73;
          --tok-add: #1a7f37;
          --tok-del: #cf222e;
          --alert-note: #0969da;
          --alert-tip: #1a7f37;
          --alert-important: #8250df;
          --alert-warning: #9a6700;
          --alert-caution: #cf222e;
          --sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
          --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --bg: #1b1b1e;
            --side: #161619;
            --fg: #ececef;
            --dim: rgba(236, 236, 239, .58);
            --faint: rgba(236, 236, 239, .36);
            --line: rgba(255, 255, 255, .1);
            --plate: rgba(255, 255, 255, .045);
            --code-bg: #232328;
            --code-head: rgba(255, 255, 255, .045);
            --link: #6cb0ff;
            --hover: rgba(255, 255, 255, .08);
            --tok-kw: #fc5fa3;
            --tok-str: #fc6a5d;
            --tok-num: #d0bf69;
            --tok-com: #7f8c98;
            --tok-type: #5dd8ff;
            --tok-add: #56d364;
            --tok-del: #ff7b72;
            --alert-note: #58a6ff;
            --alert-tip: #3fb950;
            --alert-important: #a371f7;
            --alert-warning: #d29922;
            --alert-caution: #f85149;
          }
        }
        * { box-sizing: border-box; }
        html, body { height: 100%; overflow: hidden; overscroll-behavior-y: none; }
        html { background: var(--bg); color: var(--fg); }
        body {
          margin: 0; display: flex; flex-direction: column;
          font: 15.5px/1.68 var(--sans); -webkit-font-smoothing: antialiased; text-rendering: optimizeLegibility;
        }
        button { font: inherit; color: inherit; border: 0; background: none; cursor: pointer; }

        /* Top bar */
        .md-bar {
          flex: none; position: relative; z-index: 20; height: 46px; padding: 0 16px;
          display: flex; align-items: center; justify-content: space-between; gap: 12px;
          background: var(--bg); border-bottom: .5px solid var(--line); font-size: 12.5px;
        }
        .bar-left, .bar-right { display: flex; align-items: center; gap: 8px; min-width: 0; }
        .file-badge {
          display: inline-flex; align-items: center; gap: 6px; font-weight: 600; color: var(--fg);
          min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
        }
        .file-badge svg { flex: none; color: var(--dim); }
        .meta { color: var(--faint); font-size: 12px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .icon-btn {
          width: 28px; height: 28px; border-radius: 7px; display: grid; place-items: center; color: var(--dim);
          transition: background .12s, color .12s;
        }
        .icon-btn:hover { background: var(--hover); color: var(--fg); }
        .icon-btn[hidden] { display: none; }
        .seg {
          display: inline-flex; padding: 2px; border-radius: 8px; background: var(--plate);
          border: .5px solid var(--line); gap: 2px;
        }
        .seg button {
          height: 24px; padding: 0 10px; border-radius: 6px; font-size: 12px; font-weight: 550;
          color: var(--dim); transition: background .12s, color .12s;
        }
        .seg button[aria-selected="true"] { background: var(--bg); color: var(--fg); box-shadow: 0 1px 2px rgba(0,0,0,.08); }
        .seg button:hover:not([aria-selected="true"]) { color: var(--fg); }
        .pill {
          height: 28px; padding: 0 10px; border-radius: 7px; display: inline-flex; align-items: center; gap: 5px;
          font-size: 12px; font-weight: 550; color: var(--dim); background: var(--plate); border: .5px solid var(--line);
          transition: background .12s, color .12s;
        }
        .pill:hover { background: var(--hover); color: var(--fg); }
        .pill.copied { color: var(--alert-tip); }

        /* Shell + Outline */
        .md-shell { flex: 1; min-height: 0; display: flex; overflow: hidden; }
        .md-toc {
          flex: none; width: 240px; height: 100%;
          overflow-y: auto; overscroll-behavior-y: contain;
          padding: 20px 14px 32px; border-right: .5px solid var(--line);
          background: var(--side); font-size: 12.5px; line-height: 1.4;
        }
        .md-toc::-webkit-scrollbar { width: 0; }
        html[data-toc="closed"] .md-toc, html[data-toc="none"] .md-toc, html[data-mode="raw"] .md-toc { display: none; }
        .toc-title {
          font-size: 10.5px; font-weight: 650; text-transform: uppercase; letter-spacing: .05em;
          color: var(--faint); padding: 0 8px 8px;
        }
        #tocNav { display: flex; flex-direction: column; gap: 1px; }
        .toc-item {
          display: block; padding: 5px 8px; border-radius: 6px; color: var(--dim); text-decoration: none;
          overflow: hidden; text-overflow: ellipsis; white-space: nowrap; transition: background .12s, color .12s;
        }
        .toc-item:hover { background: var(--hover); color: var(--fg); text-decoration: none; }
        .toc-item.active { background: color-mix(in srgb, var(--accent) 16%, transparent); color: var(--fg); font-weight: 600; }
        .toc-item.d1 { padding-left: 18px; }
        .toc-item.d2 { padding-left: 28px; font-size: 12px; }
        .toc-item.d3 { padding-left: 38px; font-size: 11.5px; }

        /* Main column */
        .md-main {
          flex: 1; min-width: 0; height: 100%; overflow-y: auto;
          overscroll-behavior-y: contain; scroll-behavior: smooth; scroll-padding-top: 24px;
        }
        .md-main:focus { outline: none; }
        .md-article { max-width: 820px; margin: 0 auto; padding: 36px 36px 96px; overflow-wrap: break-word; }
        html[data-mode="raw"] .md-article { display: none; }
        html[data-mode="rendered"] .md-raw { display: none; }

        /* Frontmatter */
        .md-frontmatter {
          display: flex; flex-wrap: wrap; gap: 6px 16px; margin: 0 0 24px; padding: 12px 14px;
          border-radius: 10px; background: var(--plate); border: .5px solid var(--line); font-size: 12.5px;
        }
        .fm-row { display: inline-flex; align-items: baseline; gap: 6px; }
        .md-frontmatter dt { color: var(--faint); font-weight: 600; }
        .md-frontmatter dd { margin: 0; color: var(--fg); }

        /* Typography */
        #articleBody > :first-child { margin-top: 0; }
        h1, h2, h3, h4, h5, h6 {
          position: relative; margin: 1.55em 0 .6em; font-weight: 680; line-height: 1.28; letter-spacing: -.012em;
        }
        h1 { font-size: 2em; padding-bottom: .3em; border-bottom: 1px solid var(--line); }
        h2 { font-size: 1.45em; padding-bottom: .25em; border-bottom: 1px solid var(--line); }
        h3 { font-size: 1.2em; }
        h4 { font-size: 1.05em; }
        h5 { font-size: .95em; }
        h6 { font-size: .9em; color: var(--dim); }
        .h-anchor {
          position: absolute; left: -1.1em; padding-right: .3em; opacity: 0; color: var(--faint);
          text-decoration: none; font-weight: 500; transition: opacity .12s; user-select: none;
        }
        .h-anchor::before { content: "#"; }
        h1:hover .h-anchor, h2:hover .h-anchor, h3:hover .h-anchor, h4:hover .h-anchor, h5:hover .h-anchor, h6:hover .h-anchor,
        .h-anchor:focus { opacity: 1; text-decoration: none; }
        p, ul, ol, dl, blockquote, table, .code-block, .md-alert, details, figure { margin: 0 0 1.05em; }
        a { color: var(--link); text-decoration: none; }
        a:hover { text-decoration: underline; text-underline-offset: .16em; }
        hr { border: 0; border-top: 1px solid var(--line); margin: 2em 0; }
        strong { font-weight: 650; }
        del { color: var(--dim); }
        mark { background: color-mix(in srgb, var(--accent) 26%, transparent); color: inherit; padding: .05em .22em; border-radius: 3px; }
        kbd {
          font: 600 .8em var(--mono); padding: .15em .45em; border-radius: 5px;
          background: var(--plate); border: .5px solid var(--line); box-shadow: inset 0 -1px 0 var(--line);
        }

        /* Lists */
        ul, ol { padding-left: 1.65em; }
        li { margin: .26em 0; }
        li > p { margin: .35em 0; }
        li > ul, li > ol { margin: .25em 0 .35em; }
        li.task-item { list-style: none; margin-left: -1.35em; display: flex; align-items: baseline; gap: 8px; }
        li.task-item > input[type="checkbox"] {
          margin: 0; accent-color: var(--accent); width: 14px; height: 14px; flex: none;
          position: relative; top: 2px; pointer-events: none;
        }
        li.task-item > .task-body { flex: 1; min-width: 0; }

        /* Blockquotes & Alerts */
        blockquote {
          margin-left: 0; padding: .15em 0 .15em 1.05em; border-left: 3.5px solid var(--line);
          color: var(--dim);
        }
        blockquote > :last-child { margin-bottom: 0; }
        .md-alert {
          padding: 12px 16px; border-radius: 10px; border-left: 3.5px solid var(--alert-color, var(--accent));
          background: color-mix(in srgb, var(--alert-color, var(--accent)) 8%, transparent);
        }
        .md-alert > :last-child { margin-bottom: 0; }
        .md-alert-title {
          display: flex; align-items: center; gap: 7px; font-weight: 650; font-size: 13.5px;
          color: var(--alert-color, var(--accent)); margin-bottom: 6px;
        }
        .md-alert-note { --alert-color: var(--alert-note); }
        .md-alert-tip { --alert-color: var(--alert-tip); }
        .md-alert-important { --alert-color: var(--alert-important); }
        .md-alert-warning { --alert-color: var(--alert-warning); }
        .md-alert-caution { --alert-color: var(--alert-caution); }

        /* Code */
        code { font-family: var(--mono); font-size: .86em; }
        :not(pre) > code {
          background: var(--code-bg); padding: .14em .38em; border-radius: 5px;
          border: .5px solid var(--line);
        }
        .code-block {
          border-radius: 10px; background: var(--code-bg); border: .5px solid var(--line);
          overflow: hidden;
        }
        .code-head {
          display: flex; align-items: center; justify-content: space-between; height: 32px;
          padding: 0 10px 0 13px; background: var(--code-head); border-bottom: .5px solid var(--line);
          font-size: 11.5px; color: var(--dim);
        }
        .code-lang { font-family: var(--mono); font-weight: 600; text-transform: lowercase; }
        .code-copy {
          height: 22px; padding: 0 8px; border-radius: 5px; font-size: 11px; font-weight: 550;
          color: var(--dim); transition: background .12s, color .12s;
        }
        .code-copy:hover { background: var(--hover); color: var(--fg); }
        .code-copy.copied { color: var(--alert-tip); }
        .code-block pre {
          margin: 0; padding: 13px 15px; overflow-x: auto; font: 13px/1.55 var(--mono); tab-size: 4;
        }
        .code-block pre code { font-size: inherit; background: none; border: 0; padding: 0; }
        .tok-kw { color: var(--tok-kw); font-weight: 550; }
        .tok-str { color: var(--tok-str); }
        .tok-num { color: var(--tok-num); }
        .tok-com { color: var(--tok-com); font-style: italic; }
        .tok-type { color: var(--tok-type); }
        .tok-add { color: var(--tok-add); background: color-mix(in srgb, var(--tok-add) 12%, transparent); display: inline-block; width: 100%; }
        .tok-del { color: var(--tok-del); background: color-mix(in srgb, var(--tok-del) 12%, transparent); display: inline-block; width: 100%; }

        /* Tables */
        .table-wrap { overflow-x: auto; margin: 0 0 1.15em; border-radius: 9px; border: .5px solid var(--line); }
        table { border-collapse: collapse; width: 100%; font-size: 14px; margin: 0; }
        th, td { padding: 8px 12px; border-bottom: .5px solid var(--line); text-align: left; vertical-align: top; }
        th + th, td + td { border-left: .5px solid var(--line); }
        tbody tr:last-child td { border-bottom: 0; }
        thead th { background: var(--plate); font-weight: 650; }
        tbody tr:nth-child(even) { background: color-mix(in srgb, var(--plate) 65%, transparent); }

        /* Media & Details */
        img, video, picture { max-width: 100%; height: auto; border-radius: 7px; }
        details { padding: 10px 14px; border-radius: 9px; background: var(--plate); border: .5px solid var(--line); }
        summary { cursor: pointer; font-weight: 600; }
        details[open] > summary { margin-bottom: 8px; }

        /* Footnotes */
        .md-footnotes { margin-top: 2.5em; padding-top: 1.2em; border-top: 1px solid var(--line); font-size: 13.5px; color: var(--dim); }
        .md-footnotes ol { padding-left: 1.5em; }
        .fn-ref { font-size: .78em; vertical-align: super; line-height: 0; padding: 0 2px; }
        .fn-back { margin-left: 4px; text-decoration: none; }

        /* Raw view */
        .md-raw { max-width: 1080px; margin: 0 auto; padding: 14px 0 64px; }
        .md-raw pre {
          margin: 0; font: 12.5px/1.5 var(--mono); counter-reset: line;
          white-space: normal; tab-size: 4;
        }
        .md-raw pre span {
          display: block; padding: 0 24px 0 68px; position: relative; min-height: 1.5em;
          white-space: pre-wrap; word-break: break-word;
        }
        .md-raw pre span::before {
          counter-increment: line; content: counter(line); position: absolute; left: 0; width: 50px;
          text-align: right; color: var(--faint); user-select: none;
        }

        @media (max-width: 720px) {
          .md-article { padding: 24px 20px 72px; }
          .meta { display: none; }
        }
        @media print {
          :root { --bg: #fff; --fg: #000; --dim: #444; --faint: #666; --line: #ddd; --code-bg: #f6f6f6; --link: #000; }
          html, body, .md-shell, .md-main { height: auto !important; overflow: visible !important; display: block !important; }
          .md-bar, .md-toc, .code-copy, .h-anchor { display: none !important; }
          .md-article { max-width: none; padding: 0; }
          .code-block, blockquote, .md-alert, table { break-inside: avoid; }
          h1, h2, h3, h4 { break-after: avoid; }
        }
        """
    }

    // MARK: - Parser

    private final class Parser {
        private let lines: [String]
        private let sourceURL: URL?
        private var refDefs: [String: (url: String, title: String?)] = [:]
        private var footnoteDefs: [String: String] = [:]
        private var footnoteOrder: [String] = []
        private var usedFootnotes: [String] = []
        private var slugCounts: [String: Int] = [:]
        private var headings: [Heading] = []
        private var frontmatter: [FrontmatterEntry] = []
        private var inlinedImageBytes = 0

        init(source: String, sourceURL: URL?) {
            self.lines = source.components(separatedBy: "\n")
            self.sourceURL = sourceURL
        }

        func parse() -> (html: String, headings: [Heading], frontmatter: [FrontmatterEntry]) {
            var startLine = 0
            if let fm = extractFrontmatter() {
                frontmatter = fm.entries
                startLine = fm.nextLine
            }

            // Collect reference link definitions and footnote definitions outside fenced code blocks.
            let bodyLines = extractDefinitions(from: Array(lines[startLine...]))
            var html = renderBlocks(bodyLines)

            if !usedFootnotes.isEmpty {
                var items: [String] = []
                for id in usedFootnotes {
                    guard let raw = footnoteDefs[id] else { continue }
                    let rendered = renderInline(raw)
                    let safeID = escapeAttr(id)
                    items.append("<li id=\"fn-\(safeID)\">\(rendered)<a class=\"fn-back\" href=\"#fnref-\(safeID)\" title=\"Back to text\">↩</a></li>")
                }
                if !items.isEmpty {
                    html += "\n<section class=\"md-footnotes\"><ol>\n" + items.joined(separator: "\n") + "\n</ol></section>"
                }
            }

            return (html, headings, frontmatter)
        }

        // MARK: Frontmatter

        private func extractFrontmatter() -> (entries: [FrontmatterEntry], nextLine: Int)? {
            guard lines.count >= 3, lines[0].trimmingCharacters(in: .whitespaces) == "---" else { return nil }
            let limit = min(lines.count, 80)
            var endIndex: Int?
            for i in 1..<limit {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t == "---" || t == "..." {
                    endIndex = i
                    break
                }
            }
            guard let end = endIndex, end > 1 else { return nil }
            var entries: [FrontmatterEntry] = []
            var currentKey: String?
            var currentValues: [String] = []

            func flush() {
                if let k = currentKey, !currentValues.isEmpty {
                    entries.append(FrontmatterEntry(key: k, value: currentValues.joined(separator: ", ")))
                }
                currentKey = nil
                currentValues = []
            }

            for i in 1..<end {
                let raw = lines[i]
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if (raw.hasPrefix("  ") || raw.hasPrefix("\t")) && trimmed.hasPrefix("- ") {
                    let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if currentKey != nil, !item.isEmpty {
                        currentValues.append(unquoteYAML(item))
                        continue
                    }
                    return nil
                }
                guard let colon = trimmed.firstIndex(of: ":") else { return nil }
                let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == " " }) else {
                    return nil
                }
                flush()
                let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if value.isEmpty {
                    currentKey = key
                } else {
                    entries.append(FrontmatterEntry(key: key, value: unquoteYAML(value)))
                }
            }
            flush()
            guard !entries.isEmpty else { return nil }
            return (entries, end + 1)
        }

        private func unquoteYAML(_ s: String) -> String {
            var v = s
            if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")), v.count >= 2 {
                v = String(v.dropFirst().dropLast())
            }
            if v.hasPrefix("[") && v.hasSuffix("]"), v.count >= 2 {
                let inner = String(v.dropFirst().dropLast())
                return inner.split(separator: ",").map { unquoteYAML(String($0).trimmed) }.joined(separator: ", ")
            }
            return v
        }

        // MARK: Reference & Footnote definitions

        private func extractDefinitions(from input: [String]) -> [String] {
            var output: [String] = []
            var i = 0
            var fenceChar: Character?
            var fenceLen = 0

            while i < input.count {
                let line = input[i]
                if let fc = fenceChar {
                    output.append(line)
                    if isClosingFence(line, char: fc, minLength: fenceLen) {
                        fenceChar = nil
                        fenceLen = 0
                    }
                    i += 1
                    continue
                }
                if let open = openingFence(line) {
                    fenceChar = open.char
                    fenceLen = open.length
                    output.append(line)
                    i += 1
                    continue
                }

                // Footnote definition: [^id]: text
                if let fn = parseFootnoteDefinition(line) {
                    var content = [fn.text]
                    i += 1
                    while i < input.count {
                        let next = input[i]
                        if next.hasPrefix("    ") || next.hasPrefix("\t") {
                            content.append(next.trimmingCharacters(in: .whitespaces))
                            i += 1
                        } else if next.trimmingCharacters(in: .whitespaces).isEmpty,
                                  i + 1 < input.count,
                                  (input[i + 1].hasPrefix("    ") || input[i + 1].hasPrefix("\t")) {
                            i += 1
                        } else {
                            break
                        }
                    }
                    if footnoteDefs[fn.id] == nil { footnoteOrder.append(fn.id) }
                    footnoteDefs[fn.id] = content.joined(separator: " ").trimmed
                    continue
                }

                // Reference link definition: [label]: url "title"
                if let ref = parseReferenceDefinition(line) {
                    if refDefs[ref.key] == nil {
                        refDefs[ref.key] = (ref.url, ref.title)
                    }
                    i += 1
                    continue
                }

                output.append(line)
                i += 1
            }
            return output
        }

        private func parseFootnoteDefinition(_ line: String) -> (id: String, text: String)? {
            let trimmed = dropUpToThreeSpaces(line)
            guard trimmed.hasPrefix("[^"),
                  let close = trimmed.range(of: "]:") else { return nil }
            let id = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<close.lowerBound])
            guard !id.isEmpty, !id.contains(where: { $0.isWhitespace || $0 == "]" }) else { return nil }
            let rest = String(trimmed[close.upperBound...]).trimmingCharacters(in: .whitespaces)
            return (id, rest)
        }

        private func parseReferenceDefinition(_ line: String) -> (key: String, url: String, title: String?)? {
            let trimmed = dropUpToThreeSpaces(line)
            guard trimmed.hasPrefix("["), !trimmed.hasPrefix("[^"),
                  let close = trimmed.range(of: "]:") else { return nil }
            let rawLabel = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close.lowerBound])
            let key = normalizeRefLabel(rawLabel)
            guard !key.isEmpty, !rawLabel.contains("[") else { return nil }
            let rest = String(trimmed[close.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty else { return nil }

            let url: String
            var afterURL: Substring
            if rest.hasPrefix("<"), let gt = rest.firstIndex(of: ">") {
                url = String(rest[rest.index(after: rest.startIndex)..<gt])
                afterURL = rest[rest.index(after: gt)...]
            } else if let space = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
                url = String(rest[..<space])
                afterURL = rest[space...]
            } else {
                url = rest
                afterURL = rest[rest.endIndex...]
            }
            guard !url.isEmpty else { return nil }
            let tail = String(afterURL).trimmingCharacters(in: .whitespaces)
            var title: String?
            if !tail.isEmpty {
                if (tail.hasPrefix("\"") && tail.hasSuffix("\""))
                    || (tail.hasPrefix("'") && tail.hasSuffix("'"))
                    || (tail.hasPrefix("(") && tail.hasSuffix(")")),
                   tail.count >= 2 {
                    title = String(tail.dropFirst().dropLast())
                } else {
                    return nil
                }
            }
            return (key, url, title)
        }

        private func normalizeRefLabel(_ label: String) -> String {
            label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
        }

        // MARK: Block parser

        private func renderBlocks(_ lines: [String]) -> String {
            var out: [String] = []
            var i = 0

            while i < lines.count {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)

                if trimmed.isEmpty {
                    i += 1
                    continue
                }

                // 1. Fenced code block
                if let fence = openingFence(line) {
                    var codeLines: [String] = []
                    i += 1
                    while i < lines.count {
                        if isClosingFence(lines[i], char: fence.char, minLength: fence.length) {
                            i += 1
                            break
                        }
                        codeLines.append(stripLeadingSpaces(lines[i], upTo: fence.indent))
                        i += 1
                    }
                    out.append(renderCodeBlock(codeLines.joined(separator: "\n"), language: fence.language))
                    continue
                }

                // 2. ATX Heading
                if let heading = parseATXHeading(line) {
                    out.append(emitHeading(level: heading.level, rawContent: heading.content))
                    i += 1
                    continue
                }

                // 3. Thematic break
                if isThematicBreak(line) {
                    out.append("<hr>")
                    i += 1
                    continue
                }

                // 4. Blockquote (and GitHub Alerts)
                if isBlockquoteLine(line) {
                    var quoteLines: [String] = []
                    while i < lines.count {
                        if isBlockquoteLine(lines[i]) {
                            quoteLines.append(stripBlockquotePrefix(lines[i]))
                            i += 1
                        } else if !lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                                  !isBlockStart(lines, at: i),
                                  let last = quoteLines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                            quoteLines.append(lines[i])
                            i += 1
                        } else {
                            break
                        }
                    }
                    out.append(renderBlockquote(quoteLines))
                    continue
                }

                // 5. GFM Table
                if i + 1 < lines.count, let alignments = parseTableDelimiter(lines[i + 1]),
                   let headers = splitTableRow(lines[i]), headers.count == alignments.count {
                    var rows: [[String]] = []
                    i += 2
                    while i < lines.count {
                        let rowLine = lines[i]
                        if rowLine.trimmingCharacters(in: .whitespaces).isEmpty { break }
                        if isBlockStart(lines, at: i) { break }
                        guard rowLine.contains("|"), let cells = splitTableRow(rowLine) else { break }
                        rows.append(cells)
                        i += 1
                    }
                    out.append(renderTable(headers: headers, alignments: alignments, rows: rows))
                    continue
                }

                // 6. List (ordered or unordered)
                if let firstItem = parseListMarker(line) {
                    let (listHTML, nextIndex) = parseList(lines, start: i, ordered: firstItem.ordered)
                    out.append(listHTML)
                    i = nextIndex
                    continue
                }

                // 7. Indented code block (4 spaces or tab)
                if line.hasPrefix("    ") || line.hasPrefix("\t") {
                    var codeLines: [String] = []
                    while i < lines.count {
                        let cur = lines[i]
                        if cur.hasPrefix("    ") {
                            codeLines.append(String(cur.dropFirst(4)))
                            i += 1
                        } else if cur.hasPrefix("\t") {
                            codeLines.append(String(cur.dropFirst(1)))
                            i += 1
                        } else if cur.trimmingCharacters(in: .whitespaces).isEmpty {
                            codeLines.append("")
                            i += 1
                        } else {
                            break
                        }
                    }
                    while codeLines.last?.isEmpty == true { codeLines.removeLast() }
                    out.append(renderCodeBlock(codeLines.joined(separator: "\n"), language: ""))
                    continue
                }

                // 8. HTML block (comment, self-contained, or container tag)
                if let htmlResult = parseHTMLBlock(lines, start: i) {
                    if !htmlResult.html.isEmpty { out.append(htmlResult.html) }
                    i = htmlResult.nextIndex
                    continue
                }

                // 9. Paragraph (or Setext heading)
                var paraLines: [String] = [line]
                i += 1
                var setextLevel: Int?
                while i < lines.count {
                    let next = lines[i]
                    if next.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    if let level = setextUnderlineLevel(next) {
                        setextLevel = level
                        i += 1
                        break
                    }
                    if isBlockStart(lines, at: i) { break }
                    paraLines.append(next)
                    i += 1
                }

                if let level = setextLevel {
                    let text = paraLines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                    out.append(emitHeading(level: level, rawContent: text))
                } else {
                    let content = joinParagraphLines(paraLines)
                    out.append("<p>\(renderInline(content))</p>")
                }
            }

            return out.joined(separator: "\n")
        }

        private func isBlockStart(_ lines: [String], at i: Int) -> Bool {
            let line = lines[i]
            if openingFence(line) != nil { return true }
            if parseATXHeading(line) != nil { return true }
            if isThematicBreak(line) { return true }
            if isBlockquoteLine(line) { return true }
            if parseListMarker(line) != nil { return true }
            if isStandaloneHTMLBlockStart(line) { return true }
            if i + 1 < lines.count, parseTableDelimiter(lines[i + 1]) != nil, line.contains("|") { return true }
            return false
        }

        // MARK: Headings

        private func parseATXHeading(_ line: String) -> (level: Int, content: String)? {
            let s = dropUpToThreeSpaces(line)
            var level = 0
            var idx = s.startIndex
            while idx < s.endIndex, s[idx] == "#", level < 6 {
                level += 1
                idx = s.index(after: idx)
            }
            guard level > 0 else { return nil }
            if idx < s.endIndex, s[idx] != " " && s[idx] != "\t" { return nil }
            var rest = String(s[idx...]).trimmingCharacters(in: .whitespaces)
            // Strip optional closing ### sequence preceded by whitespace.
            while rest.hasSuffix("#") {
                let without = rest.dropLast(while: { $0 == "#" })
                if without.isEmpty || without.last == " " || without.last == "\t" {
                    rest = String(without).trimmingCharacters(in: .whitespaces)
                }
                break
            }
            return (level, rest)
        }

        private func setextUnderlineLevel(_ line: String) -> Int? {
            let s = dropUpToThreeSpaces(line).trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return nil }
            if s.allSatisfy({ $0 == "=" }) { return 1 }
            if s.allSatisfy({ $0 == "-" }) { return 2 }
            return nil
        }

        private func emitHeading(level: Int, rawContent: String) -> String {
            let rendered = renderInline(rawContent)
            let plain = stripHTMLTags(rendered).trimmed
            let slug = uniqueSlug(for: plain)
            headings.append(Heading(id: slug, level: level, text: plain))
            return "<h\(level) id=\"\(escapeAttr(slug))\"><a class=\"h-anchor\" href=\"#\(escapeAttr(slug))\" aria-hidden=\"true\"></a>\(rendered)</h\(level)>"
        }

        private func uniqueSlug(for text: String) -> String {
            var base = ""
            var lastWasDash = false
            for scalar in text.lowercased().unicodeScalars {
                if CharacterSet.alphanumerics.contains(scalar) {
                    base.unicodeScalars.append(scalar)
                    lastWasDash = false
                } else if scalar == " " || scalar == "-" || scalar == "_" {
                    if !lastWasDash && !base.isEmpty {
                        base.append("-")
                        lastWasDash = true
                    }
                }
            }
            while base.hasSuffix("-") { base.removeLast() }
            if base.isEmpty { base = "section" }
            let count = slugCounts[base, default: 0]
            slugCounts[base] = count + 1
            return count == 0 ? base : "\(base)-\(count)"
        }

        // MARK: Fences & Thematic breaks

        private func openingFence(_ line: String) -> (char: Character, length: Int, indent: Int, language: String)? {
            var indent = 0
            var idx = line.startIndex
            while idx < line.endIndex, line[idx] == " ", indent < 3 {
                indent += 1
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { return nil }
            let ch = line[idx]
            guard ch == "`" || ch == "~" else { return nil }
            var length = 0
            while idx < line.endIndex, line[idx] == ch {
                length += 1
                idx = line.index(after: idx)
            }
            guard length >= 3 else { return nil }
            let info = String(line[idx...]).trimmingCharacters(in: .whitespaces)
            if ch == "`", info.contains("`") { return nil }
            let lang = info.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            return (ch, length, indent, lang)
        }

        private func isClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
            let s = dropUpToThreeSpaces(line).trimmingCharacters(in: .whitespaces)
            return s.count >= minLength && s.allSatisfy { $0 == char }
        }

        private func isThematicBreak(_ line: String) -> Bool {
            let s = dropUpToThreeSpaces(line).filter { $0 != " " && $0 != "\t" }
            guard s.count >= 3, let first = s.first, first == "-" || first == "*" || first == "_" else { return false }
            return s.allSatisfy { $0 == first }
        }

        // MARK: Blockquotes & GitHub Alerts

        private func isBlockquoteLine(_ line: String) -> Bool {
            dropUpToThreeSpaces(line).hasPrefix(">")
        }

        private func stripBlockquotePrefix(_ line: String) -> String {
            let s = dropUpToThreeSpaces(line)
            guard s.hasPrefix(">") else { return line }
            let after = s.dropFirst()
            return after.hasPrefix(" ") ? String(after.dropFirst()) : String(after)
        }

        private func renderBlockquote(_ quoteLines: [String]) -> String {
            if let first = quoteLines.first?.trimmingCharacters(in: .whitespaces),
               let alert = parseAlertTag(first) {
                let rest = Array(quoteLines.dropFirst())
                let body = renderBlocks(rest)
                return """
                <div class="md-alert md-alert-\(alert.css)">
                  <div class="md-alert-title">\(alert.icon)<span>\(alert.title)</span></div>
                  \(body)
                </div>
                """
            }
            return "<blockquote>\n\(renderBlocks(quoteLines))\n</blockquote>"
        }

        private func parseAlertTag(_ line: String) -> (css: String, title: String, icon: String)? {
            switch line.uppercased() {
            case "[!NOTE]":
                return ("note", "Note", "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"12\" cy=\"12\" r=\"10\"/><path d=\"M12 16v-4M12 8h.01\"/></svg>")
            case "[!TIP]":
                return ("tip", "Tip", "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M9 18h6M10 22h4M12 2a7 7 0 0 0-4 12.7V17h8v-2.3A7 7 0 0 0 12 2z\"/></svg>")
            case "[!IMPORTANT]":
                return ("important", "Important", "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z\"/><path d=\"M12 8v4M12 15h.01\"/></svg>")
            case "[!WARNING]":
                return ("warning", "Warning", "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M10.3 3.9 1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z\"/><path d=\"M12 9v4M12 17h.01\"/></svg>")
            case "[!CAUTION]":
                return ("caution", "Caution", "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><polygon points=\"7.86 2 16.14 2 22 7.86 22 16.14 16.14 22 7.86 22 2 16.14 2 7.86 7.86 2\"/><path d=\"M12 8v4M12 16h.01\"/></svg>")
            default:
                return nil
            }
        }

        // MARK: Lists

        private struct ListMarker {
            let ordered: Bool
            let bullet: Character
            let startNumber: Int
            let indent: Int
            let contentIndent: Int
            let rest: String
        }

        private func parseListMarker(_ line: String) -> ListMarker? {
            var indent = 0
            var idx = line.startIndex
            while idx < line.endIndex {
                if line[idx] == " " { indent += 1; idx = line.index(after: idx) }
                else if line[idx] == "\t" { indent += 4; idx = line.index(after: idx) }
                else { break }
            }
            guard idx < line.endIndex else { return nil }
            let ch = line[idx]
            if ch == "-" || ch == "*" || ch == "+" {
                let after = line.index(after: idx)
                guard after == line.endIndex || line[after] == " " || line[after] == "\t" else { return nil }
                // Don't match a thematic break like "---" or "* * *".
                if indent < 4, isThematicBreak(line) { return nil }
                var contentIdx = after
                var spaces = 0
                while contentIdx < line.endIndex, line[contentIdx] == " " || line[contentIdx] == "\t" {
                    spaces += line[contentIdx] == "\t" ? 4 : 1
                    contentIdx = line.index(after: contentIdx)
                }
                let contentIndent = indent + 1 + max(1, min(spaces, 4))
                return ListMarker(ordered: false, bullet: ch, startNumber: 1, indent: indent, contentIndent: contentIndent, rest: String(line[contentIdx...]))
            }
            if ch.isNumber {
                var numEnd = idx
                var digits = 0
                while numEnd < line.endIndex, line[numEnd].isNumber, digits < 9 {
                    digits += 1
                    numEnd = line.index(after: numEnd)
                }
                guard numEnd < line.endIndex, line[numEnd] == "." || line[numEnd] == ")" else { return nil }
                let delim = line[numEnd]
                let after = line.index(after: numEnd)
                guard after == line.endIndex || line[after] == " " || line[after] == "\t" else { return nil }
                let startNum = Int(line[idx..<numEnd]) ?? 1
                var contentIdx = after
                var spaces = 0
                while contentIdx < line.endIndex, line[contentIdx] == " " || line[contentIdx] == "\t" {
                    spaces += line[contentIdx] == "\t" ? 4 : 1
                    contentIdx = line.index(after: contentIdx)
                }
                let contentIndent = indent + digits + 1 + max(1, min(spaces, 4))
                return ListMarker(ordered: true, bullet: delim, startNumber: startNum, indent: indent, contentIndent: contentIndent, rest: String(line[contentIdx...]))
            }
            return nil
        }

        private func parseList(_ lines: [String], start: Int, ordered: Bool) -> (String, Int) {
            guard let first = parseListMarker(lines[start]) else { return ("", start) }
            let baseIndent = first.indent
            let baseBullet = first.bullet
            let startNumber = first.startNumber

            struct RawItem { var lines: [String]; var hadBlankBetween: Bool = false }
            var items: [RawItem] = []
            var loose = false
            var i = start

            while i < lines.count {
                guard let marker = parseListMarker(lines[i]),
                      marker.ordered == ordered,
                      marker.bullet == baseBullet,
                      marker.indent == baseIndent else { break }

                var itemLines: [String] = [marker.rest]
                let contentIndent = marker.contentIndent
                i += 1
                var sawBlank = false
                var inFenceChar: Character?
                var inFenceLen = 0

                while i < lines.count {
                    let cur = lines[i]
                    if let fc = inFenceChar {
                        let stripped = stripIndentColumns(cur, maxColumns: contentIndent)
                        itemLines.append(stripped)
                        if isClosingFence(stripped, char: fc, minLength: inFenceLen) {
                            inFenceChar = nil
                            inFenceLen = 0
                        }
                        i += 1
                        continue
                    }

                    if cur.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Look ahead to see if the list continues after blank line(s).
                        var peek = i
                        while peek < lines.count, lines[peek].trimmingCharacters(in: .whitespaces).isEmpty { peek += 1 }
                        if peek >= lines.count { i = peek; break }
                        let nextIndent = leadingIndentColumns(lines[peek])
                        if nextIndent >= contentIndent {
                            itemLines.append("")
                            sawBlank = true
                            i += 1
                            continue
                        }
                        if let nextMarker = parseListMarker(lines[peek]),
                           nextMarker.ordered == ordered, nextMarker.bullet == baseBullet, nextMarker.indent == baseIndent {
                            loose = true
                            i = peek
                            break
                        }
                        i = peek
                        break
                    }

                    let curIndent = leadingIndentColumns(cur)
                    if curIndent >= contentIndent {
                        if sawBlank { loose = true; sawBlank = false }
                        let stripped = stripIndentColumns(cur, maxColumns: contentIndent)
                        if let open = openingFence(stripped) {
                            inFenceChar = open.char
                            inFenceLen = open.length
                        }
                        itemLines.append(stripped)
                        i += 1
                        continue
                    }

                    // Another sibling item or nested list starting at slightly less indent?
                    if let nextMarker = parseListMarker(cur) {
                        if nextMarker.indent > baseIndent {
                            let stripped = stripIndentColumns(cur, maxColumns: min(curIndent, contentIndent))
                            itemLines.append(stripped)
                            i += 1
                            continue
                        }
                        break
                    }

                    // Lazy continuation line of paragraph inside item.
                    if !sawBlank, !isBlockStart(lines, at: i) {
                        itemLines.append(cur.trimmingCharacters(in: .whitespaces))
                        i += 1
                        continue
                    }
                    break
                }

                items.append(RawItem(lines: itemLines))
            }

            let tag = ordered ? "ol" : "ul"
            let startAttr = (ordered && startNumber != 1) ? " start=\"\(startNumber)\"" : ""
            var renderedItems: [String] = []

            for item in items {
                var itemLines = item.lines
                // Detect GFM task list item: [ ] / [x] / [X]
                var taskState: Bool?
                if let firstLine = itemLines.first {
                    if firstLine.hasPrefix("[ ] ") || firstLine == "[ ]" {
                        taskState = false
                        itemLines[0] = String(firstLine.dropFirst(min(4, firstLine.count)))
                    } else if firstLine.hasPrefix("[x] ") || firstLine.hasPrefix("[X] ") || firstLine == "[x]" || firstLine == "[X]" {
                        taskState = true
                        itemLines[0] = String(firstLine.dropFirst(min(4, firstLine.count)))
                    }
                }

                var inner = renderBlocks(itemLines)
                if !loose {
                    // Unwrap a single wrapping <p>...</p> in tight lists for compact spacing.
                    if inner.hasPrefix("<p>"), let endP = inner.range(of: "</p>") {
                        let afterP = inner[endP.upperBound...]
                        if afterP.isEmpty || afterP.hasPrefix("\n<ul") || afterP.hasPrefix("\n<ol") {
                            let pContent = String(inner[inner.index(inner.startIndex, offsetBy: 3)..<endP.lowerBound])
                            inner = pContent + String(afterP)
                        }
                    }
                }

                if let checked = taskState {
                    let checkAttr = checked ? " checked" : ""
                    renderedItems.append("<li class=\"task-item\"><input type=\"checkbox\" disabled\(checkAttr)><div class=\"task-body\">\(inner)</div></li>")
                } else {
                    renderedItems.append("<li>\(inner)</li>")
                }
            }

            return ("<\(tag)\(startAttr)>\n" + renderedItems.joined(separator: "\n") + "\n</\(tag)>", i)
        }

        // MARK: Tables

        private enum Alignment { case none, left, center, right }

        private func parseTableDelimiter(_ line: String) -> [Alignment]? {
            guard line.contains("-") else { return nil }
            guard let cells = splitTableRow(line), !cells.isEmpty else { return nil }
            var result: [Alignment] = []
            for cell in cells {
                let t = cell.trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else { return nil }
                let left = t.hasPrefix(":")
                let right = t.hasSuffix(":")
                let inner = t.dropFirst(left ? 1 : 0).dropLast(right ? 1 : 0)
                guard !inner.isEmpty, inner.allSatisfy({ $0 == "-" }) else { return nil }
                if left && right { result.append(.center) }
                else if left { result.append(.left) }
                else if right { result.append(.right) }
                else { result.append(.none) }
            }
            return result
        }

        private func splitTableRow(_ line: String) -> [String]? {
            var s = line.trimmingCharacters(in: .whitespaces)
            guard s.contains("|") else { return nil }
            if s.hasPrefix("|") { s.removeFirst() }
            if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }

            var cells: [String] = []
            var current = ""
            var i = s.startIndex
            var inCodeTicks = 0

            while i < s.endIndex {
                let ch = s[i]
                if ch == "\\", inCodeTicks == 0 {
                    let next = s.index(after: i)
                    if next < s.endIndex, s[next] == "|" {
                        current.append("|")
                        i = s.index(after: next)
                        continue
                    }
                }
                if ch == "`" {
                    var count = 0
                    var j = i
                    while j < s.endIndex, s[j] == "`" { count += 1; j = s.index(after: j) }
                    current.append(contentsOf: s[i..<j])
                    if inCodeTicks == 0 { inCodeTicks = count }
                    else if inCodeTicks == count { inCodeTicks = 0 }
                    i = j
                    continue
                }
                if ch == "|", inCodeTicks == 0 {
                    cells.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    i = s.index(after: i)
                    continue
                }
                current.append(ch)
                i = s.index(after: i)
            }
            cells.append(current.trimmingCharacters(in: .whitespaces))
            return cells
        }

        private func renderTable(headers: [String], alignments: [Alignment], rows: [[String]]) -> String {
            func alignAttr(_ a: Alignment) -> String {
                switch a {
                case .none: ""
                case .left: " style=\"text-align:left\""
                case .center: " style=\"text-align:center\""
                case .right: " style=\"text-align:right\""
                }
            }
            let headCells = zip(headers, alignments).map { h, a in
                "<th\(alignAttr(a))>\(renderInline(h))</th>"
            }.joined()
            let bodyRows = rows.map { row in
                let tds = alignments.enumerated().map { idx, a in
                    let cell = idx < row.count ? row[idx] : ""
                    return "<td\(alignAttr(a))>\(renderInline(cell))</td>"
                }.joined()
                return "<tr>\(tds)</tr>"
            }.joined(separator: "\n")
            let tbody = bodyRows.isEmpty ? "" : "\n<tbody>\n\(bodyRows)\n</tbody>"
            return "<div class=\"table-wrap\"><table>\n<thead><tr>\(headCells)</tr></thead>\(tbody)\n</table></div>"
        }

        // MARK: HTML Blocks

        private static let containerHTMLTags: Set<String> = [
            "details", "summary", "div", "section", "article", "header", "footer", "aside", "figure", "figcaption", "center",
        ]

        private static let rawHTMLBlockTags: Set<String> = [
            "table", "thead", "tbody", "tfoot", "tr", "td", "th", "picture", "video", "audio",
            "hr", "br", "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "dl", "dt", "dd",
            "blockquote", "pre", "img", "script", "style", "iframe", "noscript",
        ]

        private func isStandaloneHTMLBlockStart(_ line: String) -> Bool {
            let s = dropUpToThreeSpaces(line)
            guard s.hasPrefix("<") else { return false }
            if s.hasPrefix("<!--") { return true }
            guard let tag = leadingHTMLTagName(s) else { return false }
            return Self.containerHTMLTags.contains(tag) || Self.rawHTMLBlockTags.contains(tag)
        }

        private func parseHTMLBlock(_ lines: [String], start: Int) -> (html: String, nextIndex: Int)? {
            let first = dropUpToThreeSpaces(lines[start])
            guard first.hasPrefix("<") else { return nil }

            // HTML comment: strip completely.
            if first.hasPrefix("<!--") {
                var i = start
                while i < lines.count {
                    if lines[i].contains("-->") { return ("", i + 1) }
                    i += 1
                }
                return ("", lines.count)
            }

            guard let tag = leadingHTMLTagName(first) else { return nil }

            // Dangerous blocks: skip through closing tag.
            if ["script", "style", "iframe", "noscript"].contains(tag) {
                var i = start
                let close = "</\(tag)"
                while i < lines.count {
                    if lines[i].lowercased().contains(close) { return ("", i + 1) }
                    i += 1
                }
                return ("", lines.count)
            }

            // Container wrapper lines like <details>, </details>, <summary>Title</summary>, <div align="center">:
            // Emit just that line sanitized so Markdown inside <details> / <div> is still parsed!
            if Self.containerHTMLTags.contains(tag) {
                return (sanitizeHTML(first), start + 1)
            }

            guard Self.rawHTMLBlockTags.contains(tag) else { return nil }
            // Single-line void/self-contained HTML (e.g. <img ...>, <p align="center"><img ...></p>, <hr>)
            var blockLines: [String] = [lines[start]]
            var i = start + 1
            if !first.lowercased().contains("</\(tag)>") && !["img", "hr", "br"].contains(tag) {
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    blockLines.append(lines[i])
                    if lines[i].lowercased().contains("</\(tag)>") {
                        i += 1
                        break
                    }
                    i += 1
                }
            }
            return (sanitizeHTML(blockLines.joined(separator: "\n")), i)
        }

        private func leadingHTMLTagName(_ s: String) -> String? {
            guard s.hasPrefix("<") else { return nil }
            var idx = s.index(after: s.startIndex)
            if idx < s.endIndex, s[idx] == "/" { idx = s.index(after: idx) }
            var name = ""
            while idx < s.endIndex, s[idx].isLetter || s[idx].isNumber {
                name.append(s[idx])
                idx = s.index(after: idx)
            }
            guard !name.isEmpty else { return nil }
            if idx < s.endIndex {
                let next = s[idx]
                guard next == ">" || next == "/" || next == " " || next == "\t" else { return nil }
            }
            return name.lowercased()
        }

        // MARK: Paragraphs

        private func joinParagraphLines(_ paraLines: [String]) -> String {
            var result = ""
            for (idx, raw) in paraLines.enumerated() {
                if idx > 0 {
                    let prev = paraLines[idx - 1]
                    if prev.hasSuffix("  ") {
                        while result.hasSuffix(" ") { result.removeLast() }
                        result += "\u{000B}" // sentinel for hard <br>
                    } else if prev.hasSuffix("\\") {
                        result.removeLast()
                        result += "\u{000B}"
                    } else {
                        result += "\n"
                    }
                }
                result += idx == 0 ? raw.trimmingCharacters(in: .whitespaces) : String(raw.drop(while: { $0 == " " || $0 == "\t" }))
            }
            return result
        }

        // MARK: Inline Parser

        private func renderInline(_ text: String) -> String {
            var out = ""
            let chars = Array(text)
            let n = chars.count
            var i = 0

            while i < n {
                let ch = chars[i]

                // Hard line break sentinel
                if ch == "\u{000B}" {
                    out += "<br>\n"
                    i += 1
                    continue
                }

                // Backslash escape for ASCII punctuation
                if ch == "\\", i + 1 < n, isASCIIPunctuation(chars[i + 1]) {
                    out += escapeHTMLChar(chars[i + 1])
                    i += 2
                    continue
                }

                // Code span: `...` or ``...``
                if ch == "`" {
                    var tickCount = 0
                    while i + tickCount < n, chars[i + tickCount] == "`" { tickCount += 1 }
                    if let closeStart = findClosingTicks(chars, from: i + tickCount, count: tickCount) {
                        var inner = String(chars[(i + tickCount)..<closeStart])
                        inner = inner.replacingOccurrences(of: "\n", with: " ")
                        if inner.count >= 2, inner.first == " ", inner.last == " ", !inner.allSatisfy({ $0 == " " }) {
                            inner = String(inner.dropFirst().dropLast())
                        }
                        out += "<code>\(escapeHTML(inner))</code>"
                        i = closeStart + tickCount
                        continue
                    } else {
                        out += String(repeating: "`", count: tickCount)
                        i += tickCount
                        continue
                    }
                }

                // Image: ![alt](url "title") or ![alt][ref]
                if ch == "!", i + 1 < n, chars[i + 1] == "[" {
                    if let (html, nextIdx) = parseLinkOrImage(chars, from: i + 1, isImage: true) {
                        out += html
                        i = nextIdx
                        continue
                    }
                }

                // Footnote reference: [^id]
                if ch == "[", i + 2 < n, chars[i + 1] == "^" {
                    if let close = findChar(chars, from: i + 2, target: "]") {
                        let id = String(chars[(i + 2)..<close])
                        if !id.isEmpty, footnoteDefs[id] != nil {
                            if !usedFootnotes.contains(id) { usedFootnotes.append(id) }
                            let num = (usedFootnotes.firstIndex(of: id) ?? 0) + 1
                            let safeID = escapeAttr(id)
                            out += "<sup class=\"fn-ref\" id=\"fnref-\(safeID)\"><a href=\"#fn-\(safeID)\">[\(num)]</a></sup>"
                            i = close + 1
                            continue
                        }
                    }
                }

                // Link: [label](url "title") or [label][ref] or [ref][]
                if ch == "[" {
                    if let (html, nextIdx) = parseLinkOrImage(chars, from: i, isImage: false) {
                        out += html
                        i = nextIdx
                        continue
                    }
                }

                // Autolink or inline HTML: <...>
                if ch == "<" {
                    if let (html, nextIdx) = parseAngleConstruct(chars, from: i) {
                        out += html
                        i = nextIdx
                        continue
                    }
                }

                // Bold + Italic: *** or ___
                if (ch == "*" || ch == "_"), i + 2 < n, chars[i + 1] == ch, chars[i + 2] == ch {
                    if ch == "_" && i > 0 && isWordChar(chars[i - 1]) {
                        // Intraword underscore: literal
                    } else if let close = findDelimiter(chars, from: i + 3, char: ch, count: 3, forbidIntraword: ch == "_") {
                        let inner = String(chars[(i + 3)..<close])
                        out += "<strong><em>\(renderInline(inner))</em></strong>"
                        i = close + 3
                        continue
                    }
                }

                // Strong: ** or __
                if (ch == "*" || ch == "_"), i + 1 < n, chars[i + 1] == ch {
                    if ch == "_" && i > 0 && isWordChar(chars[i - 1]) {
                        // Intraword underscore: literal
                    } else if let close = findDelimiter(chars, from: i + 2, char: ch, count: 2, forbidIntraword: ch == "_") {
                        let inner = String(chars[(i + 2)..<close])
                        out += "<strong>\(renderInline(inner))</strong>"
                        i = close + 2
                        continue
                    }
                }

                // Strikethrough: ~~
                if ch == "~", i + 1 < n, chars[i + 1] == "~" {
                    if let close = findDelimiter(chars, from: i + 2, char: "~", count: 2, forbidIntraword: false) {
                        let inner = String(chars[(i + 2)..<close])
                        out += "<del>\(renderInline(inner))</del>"
                        i = close + 2
                        continue
                    }
                }

                // Emphasis: * or _
                if ch == "*" || ch == "_" {
                    let intraword = ch == "_" && i > 0 && isWordChar(chars[i - 1])
                    if !intraword, i + 1 < n, !chars[i + 1].isWhitespace,
                       let close = findDelimiter(chars, from: i + 1, char: ch, count: 1, forbidIntraword: ch == "_") {
                        let inner = String(chars[(i + 1)..<close])
                        out += "<em>\(renderInline(inner))</em>"
                        i = close + 1
                        continue
                    }
                }

                // Bare GFM URL autolink: https://... or http://...
                if ch == "h", (i == 0 || !isWordChar(chars[i - 1])),
                   let (linkHTML, nextIdx) = parseBareURL(chars, from: i) {
                    out += linkHTML
                    i = nextIdx
                    continue
                }

                out += escapeHTMLChar(ch)
                i += 1
            }

            return out
        }

        private func parseLinkOrImage(_ chars: [Character], from openBracket: Int, isImage: Bool) -> (String, Int)? {
            // Find matching closing ] allowing nested [] (e.g. [![alt](img)](url)).
            var depth = 0
            var i = openBracket
            let n = chars.count
            while i < n {
                if chars[i] == "\\", i + 1 < n { i += 2; continue }
                if chars[i] == "`" {
                    var tc = 0
                    while i + tc < n, chars[i + tc] == "`" { tc += 1 }
                    if let close = findClosingTicks(chars, from: i + tc, count: tc) {
                        i = close + tc
                        continue
                    }
                }
                if chars[i] == "[" { depth += 1 }
                else if chars[i] == "]" {
                    depth -= 1
                    if depth == 0 { break }
                }
                i += 1
            }
            guard i < n, chars[i] == "]" else { return nil }
            let label = String(chars[(openBracket + 1)..<i])
            let afterBracket = i + 1

            // Case 1: Inline destination: (url "title")
            if afterBracket < n, chars[afterBracket] == "(" {
                if let (dest, title, endIdx) = parseLinkDestination(chars, from: afterBracket) {
                    return (emitLinkOrImage(label: label, url: dest, title: title, isImage: isImage), endIdx)
                }
            }

            // Case 2: Reference link: [label][ref] or [label][]
            if afterBracket < n, chars[afterBracket] == "[",
               let closeRef = findChar(chars, from: afterBracket + 1, target: "]") {
                let rawRef = String(chars[(afterBracket + 1)..<closeRef])
                let key = normalizeRefLabel(rawRef.isEmpty ? label : rawRef)
                if let def = refDefs[key] {
                    return (emitLinkOrImage(label: label, url: def.url, title: def.title, isImage: isImage), closeRef + 1)
                }
            }

            // Case 3: Shortcut reference link: [label]
            let shortcutKey = normalizeRefLabel(label)
            if let def = refDefs[shortcutKey] {
                return (emitLinkOrImage(label: label, url: def.url, title: def.title, isImage: isImage), afterBracket)
            }

            return nil
        }

        private func parseLinkDestination(_ chars: [Character], from openParen: Int) -> (url: String, title: String?, endIdx: Int)? {
            let n = chars.count
            var i = openParen + 1
            while i < n, chars[i].isWhitespace { i += 1 }
            if i >= n { return nil }
            if chars[i] == ")" { return ("", nil, i + 1) }

            var url = ""
            if chars[i] == "<" {
                i += 1
                while i < n, chars[i] != ">" && chars[i] != "\n" {
                    if chars[i] == "\\", i + 1 < n { url.append(chars[i + 1]); i += 2; continue }
                    url.append(chars[i])
                    i += 1
                }
                guard i < n, chars[i] == ">" else { return nil }
                i += 1
            } else {
                var parenDepth = 0
                while i < n {
                    let c = chars[i]
                    if c == "\\", i + 1 < n, isASCIIPunctuation(chars[i + 1]) {
                        url.append(chars[i + 1])
                        i += 2
                        continue
                    }
                    if c == "(" { parenDepth += 1; url.append(c); i += 1; continue }
                    if c == ")" {
                        if parenDepth == 0 { break }
                        parenDepth -= 1
                        url.append(c)
                        i += 1
                        continue
                    }
                    if c.isWhitespace { break }
                    url.append(c)
                    i += 1
                }
            }

            while i < n, chars[i].isWhitespace { i += 1 }
            var title: String?
            if i < n, chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]
                i += 1
                var t = ""
                while i < n, chars[i] != quote {
                    if chars[i] == "\\", i + 1 < n { t.append(chars[i + 1]); i += 2; continue }
                    t.append(chars[i])
                    i += 1
                }
                guard i < n, chars[i] == quote else { return nil }
                i += 1
                title = t
                while i < n, chars[i].isWhitespace { i += 1 }
            }
            guard i < n, chars[i] == ")" else { return nil }
            return (url, title, i + 1)
        }

        private func emitLinkOrImage(label: String, url: String, title: String?, isImage: Bool) -> String {
            let titleAttr = title.map { " title=\"\(escapeAttr($0))\"" } ?? ""
            if isImage {
                let alt = escapeAttr(stripMarkdownPlainText(label))
                guard let resolved = resolveImageURL(url) else {
                    return "<span class=\"md-broken-img\">\(escapeHTML(label))</span>"
                }
                return "<img src=\"\(escapeAttr(resolved))\" alt=\"\(alt)\"\(titleAttr) loading=\"lazy\">"
            } else {
                let inner = renderInline(label)
                guard let safe = sanitizeLinkURL(url) else { return inner }
                return "<a href=\"\(escapeAttr(safe))\"\(titleAttr)>\(inner)</a>"
            }
        }

        private func parseAngleConstruct(_ chars: [Character], from start: Int) -> (String, Int)? {
            let n = chars.count
            // HTML comment inline
            if start + 3 < n, chars[start + 1] == "!", chars[start + 2] == "-", chars[start + 3] == "-" {
                var j = start + 4
                while j + 2 < n {
                    if chars[j] == "-", chars[j + 1] == "-", chars[j + 2] == ">" {
                        return ("", j + 3)
                    }
                    j += 1
                }
                return nil
            }

            guard let close = findChar(chars, from: start + 1, target: ">") else { return nil }
            let inside = String(chars[(start + 1)..<close])
            guard !inside.isEmpty, !inside.contains("\n") else { return nil }

            // URL autolink: <https://...> or <mailto:...>
            let lower = inside.lowercased()
            if (lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:")),
               !inside.contains(" ") {
                let href = sanitizeLinkURL(inside) ?? ""
                if !href.isEmpty {
                    let display = lower.hasPrefix("mailto:") ? String(inside.dropFirst(7)) : inside
                    return ("<a href=\"\(escapeAttr(href))\">\(escapeHTML(display))</a>", close + 1)
                }
            }
            // Email autolink: <user@example.com>
            if !inside.contains(" "), inside.contains("@"), !inside.hasPrefix("@"), !inside.hasSuffix("@"),
               inside.split(separator: "@").count == 2,
               inside.split(separator: "@")[1].contains(".") {
                return ("<a href=\"mailto:\(escapeAttr(inside))\">\(escapeHTML(inside))</a>", close + 1)
            }

            // Inline HTML tag (sanitized)
            let rawTag = "<\(inside)>"
            if let tagName = leadingHTMLTagName(rawTag) {
                if ["script", "style", "iframe"].contains(tagName) {
                    return ("", close + 1)
                }
                if Self.allowedHTMLTags.contains(tagName) {
                    return (sanitizeSingleTag(rawTag), close + 1)
                }
            }

            return nil
        }

        private func parseBareURL(_ chars: [Character], from start: Int) -> (String, Int)? {
            let n = chars.count
            let remaining = String(chars[start..<min(n, start + 8)])
            guard remaining.hasPrefix("https://") || remaining.hasPrefix("http://") else { return nil }
            var end = start
            while end < n {
                let c = chars[end]
                if c.isWhitespace || c == "<" || c == ">" || c == "\"" || c == "'" { break }
                end += 1
            }
            // Trim trailing sentence punctuation, keeping balanced parentheses.
            while end > start {
                let last = chars[end - 1]
                if [".", ",", ";", ":", "!", "?"].contains(last) {
                    end -= 1
                } else if last == ")" {
                    let slice = chars[start..<end]
                    let opens = slice.filter { $0 == "(" }.count
                    let closes = slice.filter { $0 == ")" }.count
                    if closes > opens { end -= 1 } else { break }
                } else {
                    break
                }
            }
            let url = String(chars[start..<end])
            guard url.count > 10, let safe = sanitizeLinkURL(url) else { return nil }
            return ("<a href=\"\(escapeAttr(safe))\">\(escapeHTML(url))</a>", end)
        }

        // MARK: Delimiter helpers

        private func findClosingTicks(_ chars: [Character], from start: Int, count: Int) -> Int? {
            let n = chars.count
            var i = start
            while i < n {
                if chars[i] == "`" {
                    var run = 0
                    while i + run < n, chars[i + run] == "`" { run += 1 }
                    if run == count { return i }
                    i += run
                } else {
                    i += 1
                }
            }
            return nil
        }

        private func findDelimiter(_ chars: [Character], from start: Int, char: Character, count: Int, forbidIntraword: Bool) -> Int? {
            let n = chars.count
            var i = start
            while i + count <= n {
                if chars[i] == "\\", i + 1 < n { i += 2; continue }
                if chars[i] == "`" {
                    var tc = 0
                    while i + tc < n, chars[i + tc] == "`" { tc += 1 }
                    if let close = findClosingTicks(chars, from: i + tc, count: tc) {
                        i = close + tc
                        continue
                    }
                    i += tc
                    continue
                }
                if chars[i] == char {
                    var run = 0
                    while i + run < n, chars[i + run] == char { run += 1 }
                    if run >= count, i > start, !chars[i - 1].isWhitespace {
                        let afterIdx = i + count
                        let badIntraword = forbidIntraword && afterIdx < n && isWordChar(chars[afterIdx])
                        if !badIntraword {
                            // For single *, skip ** unless count == 1 and run == 3 (handled as *** earlier).
                            if count == 1 && run == 2 {
                                i += run
                                continue
                            }
                            return i
                        }
                    }
                    i += run
                    continue
                }
                i += 1
            }
            return nil
        }

        private func findChar(_ chars: [Character], from start: Int, target: Character) -> Int? {
            var i = start
            while i < chars.count {
                if chars[i] == "\\", i + 1 < chars.count { i += 2; continue }
                if chars[i] == target { return i }
                i += 1
            }
            return nil
        }

        // MARK: URL Safety & Local Images

        private func sanitizeLinkURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if trimmed.hasPrefix("#") || trimmed.hasPrefix("/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
                return trimmed
            }
            // Check scheme if one is present before any '/', '?', or '#'.
            let control = trimmed.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let colon = control.firstIndex(of: ":") {
                let scheme = control[..<colon].lowercased()
                let allowed: Set<String> = sourceURL?.isFileURL == true
                    ? ["http", "https", "mailto", "tel", "file"]
                    : ["http", "https", "mailto", "tel"]
                guard allowed.contains(scheme) else { return nil }
            }
            return trimmed
        }

        private static let imageMimeByExtension: [String: String] = [
            "png": "image/png",
            "jpg": "image/jpeg",
            "jpeg": "image/jpeg",
            "gif": "image/gif",
            "webp": "image/webp",
            "svg": "image/svg+xml",
            "avif": "image/avif",
            "ico": "image/x-icon",
            "bmp": "image/bmp",
            "heic": "image/heic",
        ]

        /// Validates image URLs and inlines local relative images as data URIs when rendering a
        /// local `file://` Markdown file (since WebKit's sandboxed WebContent process cannot read
        /// sibling `file://` paths from a simulated document).
        private func resolveImageURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("https://") || lower.hasPrefix("http://") { return trimmed }
            if lower.hasPrefix("data:image/") { return trimmed }

            // Block dangerous schemes (javascript:, data:text/html, file: from remote docs).
            let control = trimmed.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            if let colon = control.firstIndex(of: ":") {
                let scheme = control[..<colon].lowercased()
                if scheme != "file" { return nil }
                guard sourceURL?.isFileURL == true else { return nil }
            }

            // Local file resolution ONLY for local file:// Markdown documents.
            guard let sourceURL, sourceURL.isFileURL else {
                // Relative image on an http(s) Markdown page resolves against the page's URL.
                return trimmed
            }

            let targetFile: URL?
            if lower.hasPrefix("file://") {
                targetFile = URL(string: trimmed)
            } else {
                // Strip query/fragment from relative file path (e.g. `img.png#gh-dark-mode-only`).
                let pathPart = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
                let cleanPath = pathPart.split(separator: "?", maxSplits: 1).first.map(String.init) ?? pathPart
                let decoded = cleanPath.removingPercentEncoding ?? cleanPath
                let baseDir = sourceURL.deletingLastPathComponent()
                targetFile = URL(fileURLWithPath: decoded, relativeTo: baseDir).standardizedFileURL
            }

            guard let file = targetFile, file.isFileURL,
                  let mime = Self.imageMimeByExtension[file.pathExtension.lowercased()] else {
                return nil
            }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = (attrs[.size] as? NSNumber)?.intValue,
                  size > 0, size <= MarkdownRenderer.maxLocalImageBytes,
                  inlinedImageBytes + size <= MarkdownRenderer.maxTotalLocalImageBytes,
                  let data = try? Data(contentsOf: file) else {
                return nil
            }
            inlinedImageBytes += data.count
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }

        // MARK: HTML Sanitizer

        private static let allowedHTMLTags: Set<String> = [
            "a", "abbr", "b", "blockquote", "br", "caption", "center", "cite", "code", "col",
            "colgroup", "dd", "del", "details", "dfn", "div", "dl", "dt", "em", "figcaption",
            "figure", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li",
            "mark", "ol", "p", "picture", "pre", "q", "rp", "rt", "ruby", "s", "samp", "section",
            "small", "source", "span", "strong", "sub", "summary", "sup", "table", "tbody", "td",
            "tfoot", "th", "thead", "time", "tr", "u", "ul", "var", "wbr",
        ]

        private static let allowedAttributes: Set<String> = [
            "id", "title", "align", "dir", "lang", "open", "colspan", "rowspan", "width", "height",
            "start", "reversed", "alt", "loading", "decoding", "type", "media", "href", "src",
        ]

        private func sanitizeHTML(_ html: String) -> String {
            // Strip dangerous paired tags with their bodies first.
            var cleaned = html
            for tag in ["script", "style", "iframe", "object", "noscript"] {
                let pattern = "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>"
                cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            }
            // Strip HTML comments.
            cleaned = cleaned.replacingOccurrences(of: "(?s)<!--.*?-->", with: "", options: .regularExpression)

            // Walk tags and sanitize each one.
            var out = ""
            var idx = cleaned.startIndex
            while idx < cleaned.endIndex {
                guard let lt = cleaned[idx...].firstIndex(of: "<") else {
                    out += String(cleaned[idx...])
                    break
                }
                out += String(cleaned[idx..<lt])
                guard let gt = cleaned[lt...].firstIndex(of: ">") else {
                    out += escapeHTML(String(cleaned[lt...]))
                    break
                }
                let rawTag = String(cleaned[lt...gt])
                out += sanitizeSingleTag(rawTag)
                idx = cleaned.index(after: gt)
            }
            return out
        }

        private func sanitizeSingleTag(_ rawTag: String) -> String {
            guard rawTag.hasPrefix("<"), rawTag.hasSuffix(">") else { return escapeHTML(rawTag) }
            let inner = String(rawTag.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.isEmpty { return "" }
            let isClosing = inner.hasPrefix("/")
            let body = isClosing ? String(inner.dropFirst()).trimmingCharacters(in: .whitespaces) : inner
            let isSelfClosing = !isClosing && body.hasSuffix("/")
            let cleanBody = isSelfClosing ? String(body.dropLast()).trimmingCharacters(in: .whitespaces) : body

            let nameEnd = cleanBody.firstIndex(where: { $0.isWhitespace }) ?? cleanBody.endIndex
            let name = String(cleanBody[..<nameEnd]).lowercased()
            guard Self.allowedHTMLTags.contains(name) else { return "" }
            if isClosing { return "</\(name)>" }

            let attrSlice = nameEnd < cleanBody.endIndex ? String(cleanBody[nameEnd...]) : ""
            let attrs = parseAndFilterAttributes(attrSlice, tag: name)
            let attrStr = attrs.isEmpty ? "" : " " + attrs.joined(separator: " ")
            return "<\(name)\(attrStr)\(isSelfClosing ? " /" : "")>"
        }

        private func parseAndFilterAttributes(_ input: String, tag: String) -> [String] {
            var result: [String] = []
            let chars = Array(input)
            let n = chars.count
            var i = 0

            while i < n {
                while i < n, chars[i].isWhitespace { i += 1 }
                if i >= n { break }
                let nameStart = i
                while i < n, !chars[i].isWhitespace && chars[i] != "=" && chars[i] != "/" { i += 1 }
                let attrName = String(chars[nameStart..<i]).lowercased()
                while i < n, chars[i].isWhitespace { i += 1 }

                var attrValue: String?
                if i < n, chars[i] == "=" {
                    i += 1
                    while i < n, chars[i].isWhitespace { i += 1 }
                    if i < n, chars[i] == "\"" || chars[i] == "'" {
                        let q = chars[i]
                        i += 1
                        let valStart = i
                        while i < n, chars[i] != q { i += 1 }
                        attrValue = String(chars[valStart..<i])
                        if i < n { i += 1 }
                    } else {
                        let valStart = i
                        while i < n, !chars[i].isWhitespace { i += 1 }
                        attrValue = String(chars[valStart..<i])
                    }
                }

                guard !attrName.isEmpty, !attrName.hasPrefix("on"), Self.allowedAttributes.contains(attrName) else {
                    continue
                }

                if attrName == "href" {
                    guard tag == "a", let val = attrValue, let safe = sanitizeLinkURL(val) else { continue }
                    result.append("href=\"\(escapeAttr(safe))\"")
                } else if attrName == "src" {
                    guard (tag == "img" || tag == "source"), let val = attrValue, let resolved = resolveImageURL(val) else { continue }
                    result.append("src=\"\(escapeAttr(resolved))\"")
                } else if let val = attrValue {
                    result.append("\(attrName)=\"\(escapeAttr(val))\"")
                } else {
                    result.append(attrName)
                }
            }
            return result
        }

        // MARK: Code Blocks + Syntax Highlighting

        private func renderCodeBlock(_ code: String, language: String) -> String {
            let lang = language.lowercased()
            let highlighted = highlightCode(code, language: lang)
            let langLabel = lang.isEmpty ? "" : "<span class=\"code-lang\">\(escapeHTML(lang))</span>"
            let langClass = lang.isEmpty ? "" : " class=\"language-\(escapeAttr(lang))\""
            return """
            <div class="code-block">
              <div class="code-head">\(langLabel)<button class="code-copy" type="button">Copy</button></div>
              <pre><code\(langClass)>\(highlighted)</code></pre>
            </div>
            """
        }

        private func highlightCode(_ code: String, language: String) -> String {
            guard !language.isEmpty, code.utf8.count <= 200_000 else { return escapeHTML(code) }
            if language == "diff" || language == "patch" {
                return code.components(separatedBy: "\n").map { line in
                    if line.hasPrefix("+") && !line.hasPrefix("+++") { return "<span class=\"tok-add\">\(escapeHTML(line))</span>" }
                    if line.hasPrefix("-") && !line.hasPrefix("---") { return "<span class=\"tok-del\">\(escapeHTML(line))</span>" }
                    if line.hasPrefix("@@") { return "<span class=\"tok-type\">\(escapeHTML(line))</span>" }
                    return escapeHTML(line)
                }.joined(separator: "\n")
            }

            guard let spec = SyntaxSpec.forLanguage(language) else { return escapeHTML(code) }
            return tokenize(code, spec: spec)
        }

        private func tokenize(_ code: String, spec: SyntaxSpec) -> String {
            let chars = Array(code)
            let n = chars.count
            var i = 0
            var out = ""

            while i < n {
                let ch = chars[i]

                // Line comment: // or # or --
                if spec.slashComments, ch == "/", i + 1 < n, chars[i + 1] == "/" {
                    let start = i
                    while i < n, chars[i] != "\n" { i += 1 }
                    out += "<span class=\"tok-com\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }
                if spec.slashComments, ch == "/", i + 1 < n, chars[i + 1] == "*" {
                    let start = i
                    i += 2
                    while i + 1 < n, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(n, i + 2)
                    out += "<span class=\"tok-com\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }
                if spec.hashComments, ch == "#" {
                    let start = i
                    while i < n, chars[i] != "\n" { i += 1 }
                    out += "<span class=\"tok-com\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }
                if spec.dashComments, ch == "-", i + 1 < n, chars[i + 1] == "-" {
                    let start = i
                    while i < n, chars[i] != "\n" { i += 1 }
                    out += "<span class=\"tok-com\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }

                // String literals
                if ch == "\"" || (spec.singleQuoteStrings && ch == "'") || (spec.backtickStrings && ch == "`") {
                    let start = i
                    let quote = ch
                    i += 1
                    while i < n {
                        if chars[i] == "\\", i + 1 < n { i += 2; continue }
                        if chars[i] == quote { i += 1; break }
                        if chars[i] == "\n" && quote != "`" { break }
                        i += 1
                    }
                    out += "<span class=\"tok-str\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }

                // Numbers
                if ch.isNumber, (i == 0 || !isIdentChar(chars[i - 1])) {
                    let start = i
                    while i < n, chars[i].isHexDigit || chars[i] == "." || chars[i] == "_" || chars[i] == "x" || chars[i] == "X" {
                        i += 1
                    }
                    out += "<span class=\"tok-num\">\(escapeHTML(String(chars[start..<i])))</span>"
                    continue
                }

                // Identifiers / Keywords / Types
                if ch.isLetter || ch == "_" || (spec.atKeywords && ch == "@") {
                    let start = i
                    i += 1
                    while i < n, isIdentChar(chars[i]) { i += 1 }
                    let word = String(chars[start..<i])
                    if spec.keywords.contains(spec.caseInsensitiveKeywords ? word.lowercased() : word) {
                        out += "<span class=\"tok-kw\">\(escapeHTML(word))</span>"
                    } else if spec.highlightPascalTypes, let first = word.first, first.isUppercase, word.count > 1,
                              word.contains(where: { $0.isLowercase }) {
                        out += "<span class=\"tok-type\">\(escapeHTML(word))</span>"
                    } else {
                        out += escapeHTML(word)
                    }
                    continue
                }

                out += escapeHTMLChar(ch)
                i += 1
            }
            return out
        }

        // MARK: Small string utilities

        private func dropUpToThreeSpaces(_ line: String) -> String {
            var idx = line.startIndex
            var count = 0
            while idx < line.endIndex, line[idx] == " ", count < 3 {
                idx = line.index(after: idx)
                count += 1
            }
            return String(line[idx...])
        }

        private func stripLeadingSpaces(_ line: String, upTo count: Int) -> String {
            var idx = line.startIndex
            var stripped = 0
            while idx < line.endIndex, line[idx] == " ", stripped < count {
                idx = line.index(after: idx)
                stripped += 1
            }
            return String(line[idx...])
        }

        private func leadingIndentColumns(_ line: String) -> Int {
            var cols = 0
            for c in line {
                if c == " " { cols += 1 }
                else if c == "\t" { cols += 4 }
                else { break }
            }
            return cols
        }

        private func stripIndentColumns(_ line: String, maxColumns: Int) -> String {
            var cols = 0
            var idx = line.startIndex
            while idx < line.endIndex, cols < maxColumns {
                if line[idx] == " " { cols += 1; idx = line.index(after: idx) }
                else if line[idx] == "\t" { cols += 4; idx = line.index(after: idx) }
                else { break }
            }
            return String(line[idx...])
        }

        private func isASCIIPunctuation(_ c: Character) -> Bool {
            guard let ascii = c.asciiValue else { return false }
            return (33...47).contains(ascii) || (58...64).contains(ascii) || (91...96).contains(ascii) || (123...126).contains(ascii)
        }

        private func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }
        private func isIdentChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

        private func stripHTMLTags(_ html: String) -> String {
            html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'")
        }

        private func stripMarkdownPlainText(_ s: String) -> String {
            s.replacingOccurrences(of: "`", with: "")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "*", with: "")
        }
    }

    // MARK: - Syntax highlighting specs

    private struct SyntaxSpec {
        let keywords: Set<String>
        var slashComments = false
        var hashComments = false
        var dashComments = false
        var singleQuoteStrings = true
        var backtickStrings = false
        var atKeywords = false
        var highlightPascalTypes = true
        var caseInsensitiveKeywords = false

        static func forLanguage(_ lang: String) -> SyntaxSpec? {
            switch lang {
            case "swift":
                return SyntaxSpec(
                    keywords: ["import", "func", "var", "let", "struct", "class", "enum", "protocol", "extension",
                               "if", "else", "guard", "switch", "case", "default", "for", "while", "repeat", "in",
                               "return", "throw", "throws", "try", "catch", "async", "await", "actor", "some", "any",
                               "private", "fileprivate", "internal", "public", "open", "static", "final", "override",
                               "mutating", "init", "deinit", "self", "Self", "super", "true", "false", "nil", "where",
                               "typealias", "associatedtype", "defer", "weak", "unowned", "as", "is", "break", "continue",
                               "@MainActor", "@Observable", "@State", "@Environment", "@Binding", "@escaping", "@objc"],
                    slashComments: true, singleQuoteStrings: false, atKeywords: true
                )
            case "js", "javascript", "ts", "typescript", "jsx", "tsx", "mjs", "cjs":
                return SyntaxSpec(
                    keywords: ["const", "let", "var", "function", "return", "if", "else", "for", "while", "do",
                               "switch", "case", "default", "break", "continue", "class", "extends", "new", "this",
                               "super", "import", "export", "from", "as", "async", "await", "try", "catch", "finally",
                               "throw", "typeof", "instanceof", "in", "of", "true", "false", "null", "undefined",
                               "interface", "type", "enum", "implements", "private", "public", "protected", "readonly"],
                    slashComments: true, backtickStrings: true
                )
            case "py", "python":
                return SyntaxSpec(
                    keywords: ["def", "class", "import", "from", "as", "return", "yield", "if", "elif", "else",
                               "for", "while", "in", "not", "and", "or", "is", "None", "True", "False", "try",
                               "except", "finally", "raise", "with", "lambda", "pass", "break", "continue", "async",
                               "await", "global", "nonlocal", "assert", "del", "match", "case"],
                    hashComments: true
                )
            case "json", "jsonc":
                return SyntaxSpec(
                    keywords: ["true", "false", "null"],
                    slashComments: lang == "jsonc", singleQuoteStrings: false, highlightPascalTypes: false
                )
            case "sh", "bash", "zsh", "shell":
                return SyntaxSpec(
                    keywords: ["if", "then", "else", "elif", "fi", "for", "do", "done", "while", "until", "case",
                               "esac", "in", "function", "return", "local", "export", "readonly", "set", "unset",
                               "echo", "cd", "exit", "true", "false"],
                    hashComments: true, backtickStrings: true, highlightPascalTypes: false
                )
            case "rs", "rust":
                return SyntaxSpec(
                    keywords: ["fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "for",
                               "in", "if", "else", "match", "loop", "while", "break", "continue", "return", "pub",
                               "mod", "use", "crate", "self", "Self", "super", "where", "async", "await", "move",
                               "ref", "type", "unsafe", "extern", "true", "false", "as", "dyn"],
                    slashComments: true, singleQuoteStrings: false
                )
            case "go", "golang":
                return SyntaxSpec(
                    keywords: ["package", "import", "func", "var", "const", "type", "struct", "interface", "map",
                               "chan", "if", "else", "for", "range", "switch", "case", "default", "select", "go",
                               "defer", "return", "break", "continue", "fallthrough", "true", "false", "nil"],
                    slashComments: true, backtickStrings: true
                )
            case "c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c", "java", "kt", "kotlin", "cs", "csharp":
                return SyntaxSpec(
                    keywords: ["int", "long", "short", "char", "float", "double", "void", "bool", "boolean", "auto",
                               "const", "static", "extern", "struct", "class", "enum", "union", "typedef", "namespace",
                               "using", "template", "typename", "public", "private", "protected", "virtual", "override",
                               "final", "if", "else", "for", "while", "do", "switch", "case", "default", "break",
                               "continue", "return", "new", "delete", "sizeof", "try", "catch", "throw", "true",
                               "false", "null", "nullptr", "this", "super", "import", "package", "val", "var", "fun"],
                    slashComments: true
                )
            case "sql":
                return SyntaxSpec(
                    keywords: ["select", "from", "where", "insert", "into", "values", "update", "set", "delete",
                               "create", "table", "drop", "alter", "index", "join", "left", "right", "inner", "outer",
                               "on", "group", "by", "order", "having", "limit", "offset", "as", "and", "or", "not",
                               "in", "is", "null", "distinct", "union", "all", "asc", "desc", "case", "when", "then",
                               "else", "end", "primary", "key", "foreign", "references", "default", "true", "false"],
                    dashComments: true, highlightPascalTypes: false, caseInsensitiveKeywords: true
                )
            case "yaml", "yml", "toml":
                return SyntaxSpec(
                    keywords: ["true", "false", "null", "yes", "no"],
                    hashComments: true, highlightPascalTypes: false
                )
            case "css", "scss":
                return SyntaxSpec(
                    keywords: ["important", "inherit", "initial", "unset", "none", "auto", "block", "inline", "flex",
                               "grid", "absolute", "relative", "fixed", "sticky", "solid", "transparent"],
                    slashComments: true, highlightPascalTypes: false
                )
            default:
                return nil
            }
        }
    }

    // MARK: - Escaping helpers

    static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeHTMLChar(_ c: Character) -> String {
        switch c {
        case "&": "&amp;"
        case "<": "&lt;"
        case ">": "&gt;"
        default: String(c)
        }
    }

    private static func escapeAttr(_ s: String) -> String {
        escapeHTML(s)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func jsonStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              var array = String(data: data, encoding: .utf8),
              array.count >= 2 else {
            return "\"\""
        }
        array.removeFirst()
        array.removeLast()
        // Escape </script> so raw markdown containing </script> can never close our script tag.
        return array.replacingOccurrences(of: "</", with: "<\\/")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private extension String {
    func dropLast(while predicate: (Character) -> Bool) -> Substring {
        var end = endIndex
        while end > startIndex {
            let prev = index(before: end)
            if predicate(self[prev]) { end = prev } else { break }
        }
        return self[startIndex..<end]
    }
}
