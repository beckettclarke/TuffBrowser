import AppKit
import Foundation
import UniformTypeIdentifiers

/// Renders plain text files (`.txt`, `.text`, `.log`, and remote `text/plain` responses) as a
/// clean, dark/light-aware HTML document with a fixed top bar, line numbers, word wrap toggle,
/// clickable URLs, copy button, and in-place reload support.
enum TextRenderer {
    static let extensions: Set<String> = ["txt", "text", "log"]

    private static let ambiguousMimeTypes: Set<String> = [
        "",
        "application/octet-stream",
        "binary/octet-stream",
        "application/unknown",
    ]

    /// Above this byte or line threshold, skip per-line DOM spans and linkification to keep huge logs fast.
    static let maxLineSpanBytes = 5 * 1024 * 1024
    static let maxLineSpanCount = 50_000

    static var contentTypes: [UTType] {
        var types: [UTType] = [.plainText]
        for ext in ["txt", "text", "log"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) { types.append(t) }
        }
        return types
    }

    static let favicon: NSImage = {
        let color = NSColor.systemTeal
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: "doc.plaintext.fill", accessibilityDescription: "Plain Text")?
            .withSymbolConfiguration(config) ?? NSImage()
    }()

    static func isTextURL(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// Whether a main-frame response should be rendered by the plain-text viewer.
    /// Assumes Markdown and JSON responses have already been checked first.
    static func isTextResponse(_ response: URLResponse) -> Bool {
        guard let url = response.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "file" || scheme == "http" || scheme == "https" else {
            return false
        }
        let type = response.mimeType?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if type == "text/html" || type == "application/xhtml+xml" || type == "application/xml"
            || type == "text/xml" || type == "text/css" || type == "text/javascript"
            || type == "application/javascript" || type.hasPrefix("image/")
            || type.hasPrefix("video/") || type.hasPrefix("audio/") || type == "application/pdf" {
            return false
        }

        if url.isFileURL {
            return isTextURL(url)
        }

        if type == "text/plain" {
            return true
        }

        guard ambiguousMimeTypes.contains(type) else { return false }
        let candidates = [
            response.url?.pathExtension,
            response.suggestedFilename.map { ($0 as NSString).pathExtension },
        ]
        return candidates.compactMap { $0?.lowercased() }.contains { extensions.contains($0) }
    }

    // MARK: - Model & Rendering

    struct DocumentInfo {
        let title: String
        let filename: String
        let lineCount: Int
        let wordCount: Int
        let byteCount: Int
        let normalized: String
        let simplifiedLarge: Bool
    }

    static func inspect(_ text: String, sourceURL: URL? = nil) -> DocumentInfo {
        let byteCount = text.utf8.count
        var normalized = text
        if normalized.hasPrefix("\u{FEFF}") { normalized.removeFirst() }
        normalized = normalized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let filename = sourceURL.map {
            let last = $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent
            return last.isEmpty || last == "/" ? ($0.host ?? "Document.txt") : last
        } ?? "Document.txt"

        let lineCount = normalized.isEmpty ? 0 : normalized.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
        let simplifiedLarge = byteCount > maxLineSpanBytes || lineCount > maxLineSpanCount
        let wordCount = simplifiedLarge ? 0 : countWords(normalized)

        return DocumentInfo(
            title: filename,
            filename: filename,
            lineCount: lineCount,
            wordCount: wordCount,
            byteCount: byteCount,
            normalized: normalized,
            simplifiedLarge: simplifiedLarge
        )
    }

    static func pageHTML(for text: String, url: URL, accentHex: String? = nil) -> String {
        let doc = inspect(text, sourceURL: url)
        return buildPage(doc, url: url, accentHex: accentHex ?? "#3b82f6")
    }

    static func updatePayload(for text: String, url: URL) -> [String: Any] {
        let doc = inspect(text, sourceURL: url)
        return [
            "title": doc.title,
            "filename": doc.filename,
            "metaText": metaText(for: doc),
            "contentHTML": contentHTML(for: doc),
            "rawText": doc.normalized,
            "simplifiedLarge": doc.simplifiedLarge,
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

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    private static func metaText(for doc: DocumentInfo) -> String {
        var parts: [String] = []
        let lineLabel = doc.lineCount == 1 ? "1 line" : "\(doc.lineCount.formatted()) lines"
        parts.append(lineLabel)
        if doc.wordCount > 0 {
            let wordLabel = doc.wordCount == 1 ? "1 word" : "\(doc.wordCount.formatted()) words"
            parts.append(wordLabel)
        }
        parts.append(formatBytes(doc.byteCount))
        return parts.joined(separator: " · ")
    }

    private static func contentHTML(for doc: DocumentInfo) -> String {
        if doc.simplifiedLarge {
            return "<div class=\"txt-plain\">\(escapeHTML(doc.normalized))</div>"
        }
        let lines = doc.normalized.isEmpty ? [""] : doc.normalized.components(separatedBy: "\n")
        return lines.map { "<span>\(linkifyAndEscape($0))</span>" }.joined()
    }

    /// Escapes HTML and turns bare `http://` / `https://` URLs into clickable links.
    static func linkifyAndEscape(_ line: String) -> String {
        guard line.contains("http://") || line.contains("https://") else {
            return escapeHTML(line)
        }
        let chars = Array(line)
        let n = chars.count
        var out = ""
        var i = 0
        while i < n {
            if chars[i] == "h",
               (i == 0 || !isWordChar(chars[i - 1])),
               let (linkHTML, nextIdx) = parseBareURL(chars, from: i) {
                out += linkHTML
                i = nextIdx
                continue
            }
            out += escapeHTMLChar(chars[i])
            i += 1
        }
        return out
    }

    private static func parseBareURL(_ chars: [Character], from start: Int) -> (String, Int)? {
        let n = chars.count
        let prefix = String(chars[start..<min(n, start + 8)])
        guard prefix.hasPrefix("https://") || prefix.hasPrefix("http://") else { return nil }
        var end = start
        while end < n {
            let c = chars[end]
            if c.isWhitespace || c == "<" || c == ">" || c == "\"" || c == "'" || c == "`" { break }
            end += 1
        }
        while end > start {
            let last = chars[end - 1]
            if [".", ",", ";", ":", "!", "?"].contains(last) {
                end -= 1
            } else if last == ")" {
                let slice = chars[start..<end]
                if slice.filter({ $0 == ")" }).count > slice.filter({ $0 == "(" }).count {
                    end -= 1
                } else {
                    break
                }
            } else if last == "]" {
                let slice = chars[start..<end]
                if slice.filter({ $0 == "]" }).count > slice.filter({ $0 == "[" }).count {
                    end -= 1
                } else {
                    break
                }
            } else {
                break
            }
        }
        let url = String(chars[start..<end])
        guard url.count > 10 else { return nil }
        return ("<a href=\"\(escapeAttr(url))\">\(escapeHTML(url))</a>", end)
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }

    // MARK: - Page template

    private static func buildPage(_ doc: DocumentInfo, url: URL, accentHex: String) -> String {
        let nonce = randomNonce()
        let meta = metaText(for: doc)
        let content = contentHTML(for: doc)
        let rawJSON = jsonStringLiteral(doc.normalized)
        let csp = "default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'"
        let linesAttr = doc.simplifiedLarge ? "off" : "on"

        return """
        <!doctype html>
        <html lang="en" data-wrap="on" data-lines="\(linesAttr)" data-large="\(doc.simplifiedLarge ? "true" : "false")">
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
        <header class="bar">
          <div class="bar-left">
            <span class="file-badge" title="\(escapeAttr(url.isFileURL ? url.path : url.absoluteString))">
              <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><path d="M14 2v6h6"/><path d="M8 13h8M8 17h8M8 9h2"/></svg>
              <span id="fileName">\(escapeHTML(doc.filename))</span>
            </span>
            <span class="meta" id="metaText">\(escapeHTML(meta))</span>
          </div>
          <div class="bar-right">
            <button class="pill toggle" id="wrapBtn" aria-pressed="true" title="Toggle word wrap">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 6h18"/><path d="M3 12h15a3 3 0 1 1 0 6h-4"/><path d="m16 16-2 2 2 2"/><path d="M3 18h7"/></svg>
              <span>Wrap</span>
            </button>
            <button class="pill toggle" id="linesBtn" aria-pressed="\(!doc.simplifiedLarge)"\(doc.simplifiedLarge ? " hidden" : "") title="Toggle line numbers">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M10 6h11M10 12h11M10 18h11"/><path d="M4 6h1v4M4 10h2M6 18H4c0-1 2-2 2-3s-1-1.5-2-1"/></svg>
              <span>Lines</span>
            </button>
            <button class="pill" id="copyBtn" title="Copy text">
              <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>
              <span>Copy</span>
            </button>
          </div>
        </header>

        <main class="txt-main" id="txtMain" tabindex="-1">
          <div class="notice" id="largeNotice"\(doc.simplifiedLarge ? "" : " hidden")>
            Large file — showing fast plain view without line numbers.
          </div>
          <div class="txt-wrap">
            <pre id="txtPre">\(content)</pre>
          </div>
        </main>

        <script nonce="\(nonce)">
        (() => {
          let rawSource = \(rawJSON);
          const root = document.documentElement;
          const mainEl = document.getElementById('txtMain');
          const txtPre = document.getElementById('txtPre');
          const fileName = document.getElementById('fileName');
          const metaText = document.getElementById('metaText');
          const wrapBtn = document.getElementById('wrapBtn');
          const linesBtn = document.getElementById('linesBtn');
          const copyBtn = document.getElementById('copyBtn');
          const largeNotice = document.getElementById('largeNotice');

          wrapBtn.addEventListener('click', (e) => {
            const on = root.dataset.wrap !== 'on';
            root.dataset.wrap = on ? 'on' : 'off';
            wrapBtn.setAttribute('aria-pressed', on);
            if (e.detail) mainEl.focus({ preventScroll: true });
          });

          linesBtn.addEventListener('click', (e) => {
            if (root.dataset.large === 'true') return;
            const on = root.dataset.lines !== 'on';
            root.dataset.lines = on ? 'on' : 'off';
            linesBtn.setAttribute('aria-pressed', on);
            if (e.detail) mainEl.focus({ preventScroll: true });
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

          copyBtn.addEventListener('click', () => copyText(rawSource, copyBtn));
          mainEl.focus({ preventScroll: true });

          window.__tuffTextUpdate = (payload) => {
            if (!payload) return;
            if (typeof payload.title === 'string') document.title = payload.title;
            if (typeof payload.filename === 'string') fileName.textContent = payload.filename;
            if (typeof payload.metaText === 'string') metaText.textContent = payload.metaText;
            if (typeof payload.contentHTML === 'string') txtPre.innerHTML = payload.contentHTML;
            if (typeof payload.rawText === 'string') rawSource = payload.rawText;
            const isLarge = !!payload.simplifiedLarge;
            root.dataset.large = isLarge ? 'true' : 'false';
            largeNotice.hidden = !isLarge;
            linesBtn.hidden = isLarge;
            if (isLarge) {
              root.dataset.lines = 'off';
              linesBtn.setAttribute('aria-pressed', 'false');
            }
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
          --fg: #1d1d1f;
          --dim: rgba(29, 29, 31, .58);
          --faint: rgba(29, 29, 31, .36);
          --line: rgba(0, 0, 0, .09);
          --plate: rgba(0, 0, 0, .035);
          --hover: rgba(0, 0, 0, .06);
          --link: #0b63ce;
          --ok: #1a7f37;
          --sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
          --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --bg: #1b1b1e;
            --fg: #ececef;
            --dim: rgba(236, 236, 239, .58);
            --faint: rgba(236, 236, 239, .34);
            --line: rgba(255, 255, 255, .1);
            --plate: rgba(255, 255, 255, .045);
            --hover: rgba(255, 255, 255, .08);
            --link: #6cb0ff;
            --ok: #3fb950;
          }
        }
        * { box-sizing: border-box; }
        html, body { height: 100%; overflow: hidden; overscroll-behavior-y: none; }
        html { background: var(--bg); color: var(--fg); }
        body {
          margin: 0; display: flex; flex-direction: column;
          font: 13px/1.5 var(--sans); -webkit-font-smoothing: antialiased;
        }
        button { font: inherit; color: inherit; border: 0; background: none; cursor: pointer; }

        /* Fixed top bar */
        .bar {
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
        .pill {
          height: 28px; padding: 0 10px; border-radius: 7px; display: inline-flex; align-items: center; gap: 5px;
          font-size: 12px; font-weight: 550; color: var(--dim); background: var(--plate); border: .5px solid var(--line);
          transition: background .12s, color .12s, border-color .12s;
        }
        .pill:hover { background: var(--hover); color: var(--fg); }
        .pill[hidden] { display: none; }
        .pill.toggle[aria-pressed="true"] {
          color: var(--fg);
          background: color-mix(in srgb, var(--accent) 16%, var(--plate));
          border-color: color-mix(in srgb, var(--accent) 34%, var(--line));
        }
        .pill.copied { color: var(--ok); }

        /* Scrollable content pane */
        .txt-main {
          flex: 1; min-height: 0; overflow: auto; overscroll-behavior-y: contain;
        }
        .txt-main:focus { outline: none; }
        .notice {
          margin: 14px 24px 0; padding: 9px 13px; border-radius: 8px; font-size: 12.5px; color: var(--dim);
          background: var(--plate); border: .5px solid var(--line);
        }
        .notice[hidden] { display: none; }
        .txt-wrap { padding: 16px 0 64px; min-width: fit-content; }
        html[data-wrap="on"] .txt-wrap { max-width: 1100px; margin: 0 auto; min-width: 0; }

        #txtPre {
          margin: 0; font: 13px/1.55 var(--mono); counter-reset: line;
          white-space: normal; tab-size: 4;
        }
        #txtPre span {
          display: block; padding: 0 24px 0 68px; position: relative; min-height: 1.55em;
          white-space: pre-wrap; word-break: break-word;
        }
        html[data-wrap="off"] #txtPre span {
          white-space: pre; word-break: normal;
        }
        #txtPre span::before {
          counter-increment: line; content: counter(line); position: absolute; left: 0; width: 50px;
          text-align: right; color: var(--faint); user-select: none; font-variant-numeric: tabular-nums;
        }
        html[data-lines="off"] #txtPre span { padding-left: 28px; }
        html[data-lines="off"] #txtPre span::before { display: none; }

        .txt-plain {
          padding: 0 28px; white-space: pre-wrap; word-break: break-word;
        }
        html[data-wrap="off"] .txt-plain { white-space: pre; word-break: normal; }

        #txtPre a { color: var(--link); text-decoration: none; }
        #txtPre a:hover { text-decoration: underline; text-underline-offset: .16em; }

        @media (max-width: 720px) {
          .meta { display: none; }
        }
        @media print {
          :root { --bg: #fff; --fg: #000; --dim: #444; --faint: #666; --line: #ddd; --link: #000; }
          html, body, .txt-main { height: auto !important; overflow: visible !important; display: block !important; }
          .bar, .notice { display: none !important; }
          .txt-wrap { max-width: none !important; padding: 0; }
          #txtPre span { padding-left: 0 !important; white-space: pre-wrap !important; }
          #txtPre span::before { display: none !important; }
        }
        """
    }

    // MARK: - Escaping

    private static func escapeHTML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s { out += escapeHTMLChar(ch) }
        return out
    }

    private static func escapeHTMLChar(_ ch: Character) -> String {
        switch ch {
        case "&": "&amp;"
        case "<": "&lt;"
        case ">": "&gt;"
        case "\"": "&quot;"
        default: String(ch)
        }
    }

    private static func escapeAttr(_ s: String) -> String {
        escapeHTML(s).replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func jsonStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else {
            return "\"\""
        }
        let inner = String(arr.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "</", with: "<\\/")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}
