#if canImport(AppKit)
import AppKit
#endif
import Foundation
import Security
#if canImport(AppKit)
import UniformTypeIdentifiers
#endif

/// Renders an email file (`.eml`, `message/rfc822`) as a page: who it's from and to, the message, and the
/// files that came with it.
///
/// **The message's HTML comes from anyone, and the page has the address of the file or website it was opened from.**
/// So it is never part of the page. It goes into a frame of its own whose `sandbox` has no `allow-scripts`, under a
/// policy that lets in nothing but pictures already in the message. Pictures on the web wait for a click: loading one
/// tells the sender the message was opened. The clean-up the page does first is for looks (no broken pictures, links
/// in new tabs); the sandbox and the policy are what keep it safe, so neither may be loosened to make a message look right.
enum MailRenderer {
    static let extensions: Set<String> = ["eml"]
    private static let mimeTypes: Set<String> = ["message/rfc822", "message/global"]
    /// What servers send for a file they don't know.
    private static let ambiguousMimeTypes: Set<String> = [
        "", "application/octet-stream", "binary/octet-stream", "application/unknown", "text/plain",
    ]

    /// Attachments aren't read until they're saved, so an email can be far bigger than the text the other viewers take.
    static let maxSourceBytes = 100 * 1024 * 1024

    #if canImport(AppKit)
    static var contentTypes: [UTType] { [UTType("com.apple.mail.email") ?? UTType(filenameExtension: "eml")].compactMap { $0 } }

    static let favicon: NSImage = {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(.init(paletteColors: [.systemBlue]))
        return NSImage(systemSymbolName: "envelope.fill", accessibilityDescription: "Email")?
            .withSymbolConfiguration(config) ?? NSImage()
    }()
    #endif

    static func isMailURL(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    static func isMailResponse(_ response: URLResponse) -> Bool {
        guard let url = response.url, let scheme = url.scheme?.lowercased(), ["file", "http", "https"].contains(scheme) else { return false }
        if url.isFileURL { return isMailURL(url) }
        let type = response.mimeType?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if mimeTypes.contains(type) { return true }
        guard ambiguousMimeTypes.contains(type) else { return false }
        return isMailURL(url) || response.suggestedFilename.map { extensions.contains(($0 as NSString).pathExtension.lowercased()) } ?? false
    }

    // MARK: - Page

    /// `token` is what the page has to show for the app to save an attachment; without one there's nothing to click.
    static func pageHTML(for message: MailMessage, content: MailMessage.Content, url: URL, accentHex: String, token: String?) -> String {
        let nonce = randomNonce()
        let last = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        let filename = last.isEmpty || last == "/" ? "Message.eml" : last
        let subject = message.subject
        // Pictures on the web are allowed here because the frame can only have what the page has too. Its own policy says less.
        let csp = "default-src 'none'; img-src data:\(content.hasHTML ? " https: http:" : ""); style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'; form-action 'none'"

        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <meta name="referrer" content="no-referrer">
        <meta name="color-scheme" content="light dark">
        <title>\(escape(subject ?? filename))</title>
        <style>
        \(pageCSS(accentHex: accentHex))
        </style>
        </head>
        <body>
        <header class="bar">
          <span class="file-badge" title="\(escape(url.isFileURL ? url.path : url.absoluteString))">
            <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="2" y="4" width="20" height="16" rx="2"/><path d="m22 7-10 7L2 7"/></svg>
            <span>\(escape(filename))</span>
          </span>
          <button class="pill" id="headersBtn" aria-pressed="false" title="Show everything the message says about where it came from">All headers</button>
        </header>
        <main id="mailMain" tabindex="-1">
          <div class="mail">
            <h1 dir="auto">\(escape(subject ?? "No subject"))</h1>
            \(peopleHTML(message))
            <pre id="allHeaders" hidden>\(allHeadersHTML(message))</pre>
            \(attachmentsHTML(message, content, canSave: token != nil))
            \(noticesHTML(content))
            <div class="notice" id="remoteNotice" hidden>
              <span>Pictures from the web are blocked, so the sender can’t tell you opened this.</span>
              <button class="pill" id="remoteBtn">Load pictures</button>
            </div>
            \(bodyHTML(message, content))
          </div>
        </main>
        <script nonce="\(nonce)">
        (() => {
          const token = \((token ?? "").scriptStringLiteral);
          const main = document.getElementById('mailMain');
          const headersBtn = document.getElementById('headersBtn');
          const allHeaders = document.getElementById('allHeaders');
          headersBtn.addEventListener('click', () => {
            allHeaders.hidden = !allHeaders.hidden;
            headersBtn.setAttribute('aria-pressed', !allHeaders.hidden);
          });
          for (const more of document.querySelectorAll('.more')) {
            more.addEventListener('click', () => { more.nextElementSibling.hidden = false; more.remove(); });
          }
          const save = (index) => window.webkit?.messageHandlers?.tuffMail?.postMessage({ token, type: 'save', index }).catch(() => {});
          const files = [...document.querySelectorAll('.file')];
          files.forEach((file, index) => file.addEventListener('click', () => save(index)));
          document.getElementById('saveAll')?.addEventListener('click', async () => {
            for (let i = 0; i < files.length; i++) await save(i);
          });
          main.focus({ preventScroll: true });
          \(content.hasHTML ? frameScript(message, content) : "")
        })();
        </script>
        </body>
        </html>
        """
    }

    // MARK: - Top of the message

    private static func peopleHTML(_ message: MailMessage) -> String {
        var rows: [String] = []
        let from = message.addresses("From")
        func row(_ label: String, _ people: [MailMessage.Address]) {
            guard !people.isEmpty else { return }
            // Mailing lists can have hundreds of people.
            let shown = 8
            let list = { (some: ArraySlice<MailMessage.Address>) in some.map(personHTML).joined(separator: ", ") }
            var html = list(people.prefix(shown))
            if people.count > shown {
                html += " <button class=\"more\">and \(people.count - shown) more</button><span hidden>, \(list(people.dropFirst(shown)))</span>"
            }
            rows.append("<dt>\(label)</dt><dd>\(html)</dd>")
        }
        row("From", from)
        let replyTo = message.addresses("Reply-To")
        if Set(replyTo.map { $0.address.lowercased() }) != Set(from.map { $0.address.lowercased() }) { row("Reply to", replyTo) }
        row("To", message.addresses("To"))
        row("Cc", message.addresses("Cc"))
        row("Bcc", message.addresses("Bcc"))
        if let date = message.date {
            let format = DateFormatter()
            format.dateStyle = .full
            format.timeStyle = .short
            rows.append("<dt>Date</dt><dd title=\"\(escape(message.header("Date") ?? ""))\">\(escape(format.string(from: date)))</dd>")
        } else if let date = message.header("Date") {
            rows.append("<dt>Date</dt><dd>\(escape(date))</dd>")
        }
        return rows.isEmpty ? "" : "<dl class=\"people\">\(rows.joined())</dl>"
    }

    /// The address always shows: a name can say anything.
    private static func personHTML(_ person: MailMessage.Address) -> String {
        if person.name.isEmpty || person.name == person.address { return "<bdi>\(escape(person.address))</bdi>" }
        let address = person.address.isEmpty ? "" : " <bdi class=\"address\">&lt;\(escape(person.address))&gt;</bdi>"
        return "<bdi class=\"name\">\(escape(person.name))</bdi>\(address)"
    }

    private static func allHeadersHTML(_ message: MailMessage) -> String {
        message.root.headers.map { "<b>\(escape($0.name)):</b> \(escape(MailMessage.clean(MailMessage.decodeWords($0.value))))" }.joined(separator: "\n")
    }

    private static func attachmentsHTML(_ message: MailMessage, _ content: MailMessage.Content, canSave: Bool) -> String {
        guard !content.attachments.isEmpty else { return "" }
        let files = content.attachments.map { file in
            let ext = (file.filename as NSString).pathExtension
            let name = escape(file.filename)
            return """
            <button class="file" title="\(canSave ? "Save " : "")\(name)"\(canSave ? "" : " disabled")><span class="ext">\(escape(ext.isEmpty ? "File" : String(ext.prefix(4)).uppercased()))</span>\
            <span class="file-name"><bdi>\(name)</bdi></span><span class="size">\(formatBytes(message.size(of: file.part)))</span></button>
            """
        }
        let all = canSave && files.count > 1 ? "<button class=\"pill\" id=\"saveAll\">Save all \(files.count)</button>" : ""
        return "<div class=\"files\">\(files.joined())\(all)</div>"
    }

    private static func noticesHTML(_ content: MailMessage.Content) -> String {
        var notices: [String] = []
        if content.encrypted { notices.append("This message is encrypted. Only the person it was sent to can read it, in their email app.") }
        if content.tooBig { notices.append("Some of this message is too long to show. It’s with the attachments.") }
        return notices.map { "<div class=\"notice\"><span>\($0)</span></div>" }.joined()
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        return kb < 1024 ? String(format: "%.0f KB", kb) : String(format: "%.1f MB", kb / 1024)
    }

    // MARK: - Body

    /// A message of plain text and pictures is part of the page, in its colours. One with HTML gets its frame from `frameScript`.
    private static func bodyHTML(_ message: MailMessage, _ content: MailMessage.Content) -> String {
        if content.hasHTML { return "<div class=\"paper\" id=\"paper\"></div>" }
        let pieces = content.pieces.map { pieceHTML($0, message) }
        if pieces.allSatisfy(\.isEmpty) {
            return content.encrypted || content.tooBig ? "" : "<p class=\"empty\">This message has no text.</p>"
        }
        return "<div class=\"text\">\(pieces.joined())</div>"
    }

    private static func pieceHTML(_ piece: MailMessage.Piece, _ message: MailMessage) -> String {
        switch piece {
        case .html(let part): return message.text(of: part)
        case .text(let part):
            let flowed = part.typeParameters["format"]?.lowercased() == "flowed"
            return textHTML(message.text(of: part), flowed: flowed, joinsWords: part.typeParameters["delsp"]?.lowercased() == "yes")
        case .image(let part):
            return pictureURL(part, message).map { "<p><img src=\"\($0)\" alt=\"\(escape(part.givenName ?? ""))\"></p>" } ?? ""
        }
    }

    private static func pictureURL(_ part: MailMessage.Part, _ message: MailMessage) -> String? {
        MailMessage.pictureType(of: part).map { "data:\($0);base64," + message.bytes(of: part).base64EncodedString() }
    }

    /// Plain text with its links and its quotes (`> `) made out.
    static func textHTML(_ text: String, flowed: Bool = false, joinsWords: Bool = false) -> String {
        let text = text.trimmingCharacters(in: .newlines)
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        var lines: [(depth: Int, text: String, open: Bool)] = []
        for line in text.components(separatedBy: "\n") {
            var rest = Substring(line)
            var depth = 0
            while rest.first == ">" {
                depth += 1
                rest = rest.dropFirst()
                // "> > a" as well as ">> a", but not the spaces that indent quoted code.
                if !flowed, rest.hasPrefix(" >") { rest = rest.dropFirst() }
            }
            if depth > 0 || flowed, rest.first == " " { rest = rest.dropFirst() }
            // Text that flows (RFC 3676): a space at the end of a line means that it goes on.
            let open = flowed && rest.hasSuffix(" ") && rest != "-- "
            if open, joinsWords { rest = rest.dropLast() }
            if let last = lines.last, last.open, last.depth == depth, rest != "-- " {
                lines[lines.count - 1].text += rest
                lines[lines.count - 1].open = open
            } else {
                lines.append((depth, String(rest), open))
            }
        }
        var out = ""
        var i = 0
        while i < lines.count {
            let depth = lines[i].depth
            var run: [String] = []
            while i < lines.count, lines[i].depth == depth { run.append(linked(lines[i].text)); i += 1 }
            // Nested only so far: a line can start with any number of ">".
            let quotes = min(depth, 8)
            out += quotes == 0 ? "<div>" : String(repeating: "<blockquote>", count: quotes)
            // The last line break of a block isn't drawn, so an empty last line takes another.
            out += run.joined(separator: "\n") + (run.last == "" ? "\n" : "")
            out += quotes == 0 ? "</div>" : String(repeating: "</blockquote>", count: quotes)
        }
        return out
    }

    /// Escaped, with web addresses as links. `<a ` can only be one of those links, as the text's own "<" are escaped.
    private static func linked(_ line: String) -> String {
        TextRenderer.linkifyAndEscape(line).replacingOccurrences(of: "<a href=", with: "<a target=\"_blank\" rel=\"noopener noreferrer\" href=")
    }

    // MARK: - The message's own HTML

    private static func frameScript(_ message: MailMessage, _ content: MailMessage.Content) -> String {
        let pieces = content.pieces.map { piece in
            let isHTML = if case .html = piece { true } else { false }
            return "[\(isHTML), \(pieceHTML(piece, message).scriptStringLiteral)]"
        }
        var written: [ObjectIdentifier: Int] = [:]
        var pictures: [String] = []
        var names: [String] = []
        for (name, part) in content.pictures {
            if written[ObjectIdentifier(part)] == nil {
                guard let url = pictureURL(part, message) else { continue }
                written[ObjectIdentifier(part)] = pictures.count
                pictures.append(url.scriptStringLiteral)
            }
            names.append("[\(name.scriptStringLiteral), pictures[\(written[ObjectIdentifier(part)]!)]]")
        }
        return """
        const pieces = [\(pieces.joined(separator: ", "))];
          const pictures = [\(pictures.joined(separator: ", "))];
          const named = new Map([\(names.joined(separator: ", "))]);
          \(frameJS)
        """
    }

    private static let frameJS = #"""
    const paper = document.getElementById('paper');
          const notice = document.getElementById('remoteNotice');
          let frame = null;
          let blocked = false;

          // Where a picture comes from, or '' for nowhere.
          const source = (value, remote) => {
            const url = value.trim();
            if (/^cid:/i.test(url)) {
              const id = url.slice(4);
              let plain = id;
              try { plain = decodeURIComponent(id); } catch {}
              return named.get(plain) || named.get(id) || '';
            }
            if (named.has(url)) return named.get(url);
            if (/^data:image\//i.test(url)) return url;
            if (/^(https?:)?\/\//i.test(url)) {
              blocked = blocked || !remote;
              return remote ? (url.startsWith('//') ? 'https:' + url : url) : '';
            }
            return '';
          };
          const styles = (css, remote) => css
            .replace(/@import[^;]*;?/gi, '')
            .replace(/url\(\s*(?:"([^"]*)"|'([^']*)'|([^)"'\s]*))\s*\)/gi,
              (_, a, b, c) => `url("${source(a ?? b ?? c ?? '', remote).replace(/["\\\n]/g, encodeURIComponent)}")`);

          const tidy = (doc, remote) => {
            for (const el of doc.querySelectorAll('script, iframe, frame, embed, applet, base, link, meta, title')) el.remove();
            // What's inside these is for programs that can't play them.
            for (const el of doc.querySelectorAll('video, audio, object')) el.replaceWith(...el.childNodes);
            for (const el of doc.querySelectorAll('style')) el.textContent = styles(el.textContent, remote);
            for (const el of doc.querySelectorAll('*')) {
              const link = /^(a|area)$/i.test(el.localName);
              for (const { name, value } of [...el.attributes]) {
                const key = name.toLowerCase();
                if (key.startsWith('on') || ['ping', 'target', 'action', 'formaction', 'autofocus', 'srcdoc'].includes(key)) {
                  el.removeAttribute(name);
                } else if (key === 'style') {
                  el.setAttribute(name, styles(value, remote));
                } else if (key === 'srcset') {
                  if (/(^|[\s,])(https?:)?\/\//i.test(value)) blocked = blocked || !remote;
                  if (!remote) el.removeAttribute(name);
                } else if (['src', 'background', 'poster'].includes(key) || (!link && /^(xlink:)?href$/.test(key) && !value.startsWith('#'))) {
                  const url = source(value, remote);
                  if (url) el.setAttribute(name, url); else el.removeAttribute(name);
                } else if (link && /^(xlink:)?href$/.test(key)) {
                  const url = value.trim();
                  if (url.startsWith('#')) continue;
                  if (!/^(https?:|mailto:|tel:|www\.)/i.test(url)) { el.removeAttribute(name); continue; }
                  if (/^www\./i.test(url)) el.setAttribute(name, 'https://' + url);
                  el.setAttribute('target', '_blank');
                  el.setAttribute('rel', 'noopener noreferrer');
                }
              }
            }
          };

          const build = (remote) => {
            blocked = false;
            const parse = (html) => new DOMParser().parseFromString(html, 'text/html');
            const first = Math.max(0, pieces.findIndex(([isHTML]) => isHTML));
            const doc = parse(pieces[first][1]);
            const add = ([isHTML, html], before) => {
              const other = parse(html);
              const box = doc.createElement('div');
              if (!isHTML) box.className = 'tuff-text';
              if (other.head) doc.head.append(...other.head.querySelectorAll('style'));
              if (other.body) box.append(...other.body.childNodes);
              if (before) doc.body.prepend(box); else doc.body.append(box);
            };
            pieces.slice(0, first).reverse().forEach((piece) => add(piece, true));
            pieces.slice(first + 1).forEach((piece) => add(piece, false));
            tidy(doc, remote);
            notice.hidden = !blocked;

            const policy = `default-src 'none'; style-src 'unsafe-inline'; img-src data:${remote ? ' https: http:' : ''}; form-action 'none'`;
            const head = `<meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${policy}">`
              + '<meta name="referrer" content="no-referrer"><meta http-equiv="x-dns-prefetch-control" content="off">'
              + '<style>:root { color-scheme: light; background: #fff; color: #000; overflow: auto hidden; }'
              + 'body { margin: 20px; font: 14px/1.5 -apple-system, "Segoe UI", sans-serif; overflow-wrap: break-word; }'
              + 'img:not([height]) { max-width: 100%; }'
              + '.tuff-text { white-space: pre-wrap; } .tuff-text blockquote { margin: 0; padding-left: 12px; border-left: 2px solid #ccc; color: #555; }</style>';

            // A new frame each time: a policy once given to a document can't be taken back.
            const next = document.createElement('iframe');
            // Same origin, so the page can write to it and measure it. Without allow-scripts nothing in it runs.
            next.sandbox = 'allow-same-origin allow-popups allow-popups-to-escape-sandbox';
            next.title = 'Message';
            const top = main.scrollTop;
            paper.replaceChildren(next);
            frame = next;
            // Written, not `srcdoc`: that is never laid out in quirks mode, which older messages count on.
            const inner = next.contentDocument;
            inner.open();
            // With its own doctype: an older one closes the gaps under pictures stacked in a table.
            inner.write((doc.doctype ? new XMLSerializer().serializeToString(doc.doctype) : '') + '<html><head>' + head + doc.head.innerHTML + '</head>' + doc.body.outerHTML + '</html>');
            inner.close();
            fit();
            main.scrollTop = top;
            watch();
          };

          // As tall as the message, so that the page scrolls and not the frame.
          const fit = () => {
            const inner = frame?.contentDocument;
            if (!inner?.body) return;
            const top = main.scrollTop;
            frame.style.height = '0';
            const root = inner.documentElement;
            const wide = Math.max(root.scrollWidth, inner.body.scrollWidth) > frame.clientWidth + 1;
            const height = Math.max(root.scrollHeight, root.offsetHeight, inner.body.scrollHeight) + (wide ? 16 : 0);
            frame.style.height = Math.min(Math.max(height, 40), 200000) + 'px';
            main.scrollTop = top;
          };
          // Pictures take a moment, and the frame can't tell: with its scripts off, WebKit calls no listeners in it.
          let checks = [];
          const watch = () => {
            checks.forEach(clearTimeout);
            checks = [30, 120, 300, 700, 1500, 3000, 6000, 12000].map((wait) => setTimeout(fit, wait));
          };
          let width = 0;
          new ResizeObserver(() => {
            if (paper.clientWidth !== width) { width = paper.clientWidth; fit(); }
          }).observe(paper);
          document.getElementById('remoteBtn').addEventListener('click', () => build(true));
          build(false);
    """#

    // MARK: - Style

    private static func pageCSS(accentHex: String) -> String {
        """
        :root {
          color-scheme: light dark;
          --accent: \(accentHex);
          --bg: #fbfaf8; --fg: #1d1d1f; --dim: rgba(29, 29, 31, .6); --faint: rgba(29, 29, 31, .4);
          --line: rgba(0, 0, 0, .09); --plate: rgba(0, 0, 0, .035); --hover: rgba(0, 0, 0, .06); --link: #0b63ce;
          --sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
          --mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace;
        }
        @media (prefers-color-scheme: dark) {
          :root {
            --bg: #1b1b1e; --fg: #ececef; --dim: rgba(236, 236, 239, .6); --faint: rgba(236, 236, 239, .4);
            --line: rgba(255, 255, 255, .1); --plate: rgba(255, 255, 255, .045); --hover: rgba(255, 255, 255, .08); --link: #6cb0ff;
          }
        }
        * { box-sizing: border-box; }
        [hidden] { display: none !important; }
        html, body { height: 100%; overflow: hidden; overscroll-behavior-y: none; }
        html { background: var(--bg); color: var(--fg); }
        body { margin: 0; display: flex; flex-direction: column; font: 13px/1.5 var(--sans); -webkit-font-smoothing: antialiased; }
        button { font: inherit; color: inherit; border: 0; background: none; padding: 0; cursor: pointer; }
        a { color: var(--link); text-decoration: none; }
        a:hover { text-decoration: underline; text-underline-offset: .16em; }

        .bar {
          flex: none; height: 46px; padding: 0 16px; display: flex; align-items: center; justify-content: space-between; gap: 12px;
          background: var(--bg); border-bottom: .5px solid var(--line); font-size: 12.5px;
        }
        .file-badge { display: inline-flex; align-items: center; gap: 6px; font-weight: 600; min-width: 0; }
        .file-badge svg { flex: none; color: var(--dim); }
        .file-badge span { white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .pill {
          flex: none; height: 28px; padding: 0 10px; border-radius: 7px; font-size: 12px; font-weight: 550; color: var(--dim);
          background: var(--plate); border: .5px solid var(--line); transition: background .12s, color .12s, border-color .12s;
        }
        .pill:hover { background: var(--hover); color: var(--fg); }
        .pill[aria-pressed="true"] {
          color: var(--fg); background: color-mix(in srgb, var(--accent) 16%, var(--plate)); border-color: color-mix(in srgb, var(--accent) 34%, var(--line));
        }

        main { flex: 1; min-height: 0; overflow: auto; overscroll-behavior-y: contain; }
        main:focus { outline: none; }
        .mail { max-width: 860px; margin: 0 auto; padding: 26px 24px 64px; }
        h1 { margin: 0 0 14px; font-size: 22px; line-height: 1.3; font-weight: 650; letter-spacing: -.01em; overflow-wrap: anywhere; }
        .people { margin: 0 0 18px; display: grid; grid-template-columns: auto 1fr; gap: 3px 12px; }
        .people dt { color: var(--faint); text-align: right; }
        .people dd { margin: 0; min-width: 0; overflow-wrap: anywhere; }
        .people .name { font-weight: 600; }
        .people .address { color: var(--dim); }
        .more { color: var(--link); }
        #allHeaders {
          margin: 0 0 18px; padding: 12px 14px; border-radius: 10px; background: var(--plate); border: .5px solid var(--line);
          font: 11.5px/1.6 var(--mono); white-space: pre-wrap; overflow-wrap: anywhere; color: var(--dim);
        }
        #allHeaders b { color: var(--fg); font-weight: 600; }

        .files { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; margin: 0 0 18px; }
        .file {
          display: inline-flex; align-items: center; gap: 8px; max-width: 300px; height: 38px; padding: 0 12px 0 7px; border-radius: 9px;
          background: var(--plate); border: .5px solid var(--line); transition: background .12s;
        }
        .file:not([disabled]):hover { background: var(--hover); }
        .file[disabled] { cursor: default; }
        .ext {
          flex: none; min-width: 34px; padding: 4px 5px; border-radius: 5px; text-align: center; font-size: 9.5px; line-height: 1.4; font-weight: 700;
          letter-spacing: .02em; background: color-mix(in srgb, var(--accent) 20%, transparent);
        }
        .file-name { font-weight: 550; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .size { flex: none; color: var(--faint); font-size: 12px; }
        .notice {
          display: flex; align-items: center; justify-content: space-between; gap: 12px; margin: 0 0 18px; padding: 8px 8px 8px 13px; min-height: 44px;
          border-radius: 9px; font-size: 12.5px; color: var(--dim); background: var(--plate); border: .5px solid var(--line);
        }

        /* Messages are written for a white page. */
        .paper { border-radius: 10px; overflow: hidden; background: #fff; border: .5px solid var(--line); }
        .paper iframe { display: block; width: 100%; height: 0; border: 0; color-scheme: light; }
        .text { padding-top: 18px; border-top: .5px solid var(--line); font-size: 14px; line-height: 1.55; white-space: pre-wrap; overflow-wrap: anywhere; }
        .text p { margin: 12px 0; }
        .text img { max-width: 100%; border-radius: 6px; }
        blockquote { margin: 0; padding-left: 12px; border-left: 2px solid var(--line); color: var(--dim); }
        .empty { color: var(--faint); }

        @media print {
          :root { --bg: #fff; --fg: #000; --dim: #444; --faint: #666; --line: #ddd; }
          html, body, main { height: auto !important; overflow: visible !important; display: block !important; }
          .bar, #remoteNotice, #saveAll { display: none !important; }
          .mail { max-width: none; padding: 0; }
          .paper { border: 0; }
        }
        """
    }

    // MARK: - Helpers

    private static func escape(_ text: String) -> String {
        MarkdownRenderer.escapeHTML(text).replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}
