import AppKit
import Observation
import WebKit

/// User-defined CSS, JavaScript, and zapped element selectors for one site (`host` and its subdomains).
struct SiteMod: Codable, Identifiable, Equatable {
    var id = UUID()
    var host: String
    var css: String = ""
    var js: String = ""
    var zappedSelectors: [String] = []
    var enabled: Bool = true

    var hasContent: Bool {
        !css.trimmed.isEmpty || !js.trimmed.isEmpty || !zappedSelectors.isEmpty
    }
}

/// Manages per-site CSS/JS mods and zapped elements. Each enabled mod is injected via URL-pattern
/// `WKUserScript` in `WebEngine.scriptWorld` so unrelated pages pay zero cost.
@Observable
final class SiteMods {
    static let shared = SiteMods()
    static let handlerName = "tuffSiteMod"

    private(set) var mods: [SiteMod] = []

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    @ObservationIgnored private var installedScripts: [WKUserScript] = []
    @ObservationIgnored private static let messageHandler = MessageHandler()

    init(file: URL = Paths.appSupport.appendingPathComponent("site-mods.json")) {
        self.file = file
        if let saved = DataFile.loadList(SiteMod.self, from: file).value {
            mods = saved
        }
        rebuildScripts()
    }

    static func normalizeHost(_ raw: String) -> String? {
        var text = raw.trimmed.lowercased()
        if text.contains("://"), let url = URL(string: text), let host = url.host(percentEncoded: false) {
            text = host.lowercased()
        } else if let slash = text.firstIndex(of: "/") {
            text = String(text[..<slash])
        }
        if text.hasPrefix("www.") { text = String(text.dropFirst(4)) }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: ".* "))
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        return text
    }

    func attach(_ controller: WKUserContentController) {
        controllers.add(controller)
        controller.add(Self.messageHandler, contentWorld: WebEngine.scriptWorld, name: Self.handlerName)
        for script in installedScripts {
            controller.addUserScript(script)
        }
    }

    func mod(forHost rawHost: String) -> SiteMod? {
        guard let host = Self.normalizeHost(rawHost) else { return nil }
        return mods.first { $0.host == host }
    }

    func upsert(host rawHost: String, css: String, js: String, enabled: Bool = true) {
        guard let host = Self.normalizeHost(rawHost) else { return }
        if let idx = mods.firstIndex(where: { $0.host == host }) {
            mods[idx].css = css
            mods[idx].js = js
            mods[idx].enabled = enabled
        } else {
            mods.append(SiteMod(host: host, css: css, js: js, zappedSelectors: [], enabled: enabled))
            mods.sort { $0.host < $1.host }
        }
        saveAndRebuild()
    }

    func addZappedSelector(_ selector: String, forHost rawHost: String) {
        let sel = selector.trimmed
        guard !sel.isEmpty, let host = Self.normalizeHost(rawHost) else { return }
        if let idx = mods.firstIndex(where: { $0.host == host }) {
            if !mods[idx].zappedSelectors.contains(sel) {
                mods[idx].zappedSelectors.append(sel)
            }
            mods[idx].enabled = true
        } else {
            mods.append(SiteMod(host: host, css: "", js: "", zappedSelectors: [sel], enabled: true))
            mods.sort { $0.host < $1.host }
        }
        saveAndRebuild()
    }

    func clearZapped(for id: UUID) {
        guard let idx = mods.firstIndex(where: { $0.id == id }) else { return }
        mods[idx].zappedSelectors.removeAll()
        if !mods[idx].hasContent { mods.remove(at: idx) }
        saveAndRebuild()
    }

    func toggle(id: UUID) {
        guard let idx = mods.firstIndex(where: { $0.id == id }) else { return }
        mods[idx].enabled.toggle()
        saveAndRebuild()
    }

    func remove(id: UUID) {
        mods.removeAll { $0.id == id }
        saveAndRebuild()
    }

    private func saveAndRebuild() {
        if let data = try? JSONEncoder().encode(mods) {
            DataFile.write(data, to: file, item: .sites, retry: { [weak self] in self?.saveAndRebuild() })
        }
        rebuildScripts()
    }

    private func rebuildScripts() {
        let removeSel = NSSelectorFromString("_removeUserScript:")
        for controller in controllers.allObjects where controller.responds(to: removeSel) {
            for old in installedScripts { controller.perform(removeSel, with: old) }
        }
        installedScripts = mods.compactMap { mod -> WKUserScript? in
            guard mod.enabled, mod.hasContent else { return nil }
            let source = Self.buildScript(for: mod)
            let patterns = [
                "http://\(mod.host)/*", "https://\(mod.host)/*",
                "http://*.\(mod.host)/*", "https://*.\(mod.host)/*",
            ]
            return ExtensionContentScripts.makeScript(
                source: source, time: .atDocumentEnd, mainFrameOnly: false,
                include: patterns, exclude: [], world: WebEngine.scriptWorld
            )
        }
        for controller in controllers.allObjects {
            for script in installedScripts { controller.addUserScript(script) }
        }
    }

    static func buildScript(for mod: SiteMod) -> String {
        var cssParts: [String] = []
        if !mod.zappedSelectors.isEmpty {
            let joined = mod.zappedSelectors.joined(separator: ",\n")
            cssParts.append("\(joined) { display: none !important; }")
        }
        if !mod.css.trimmed.isEmpty {
            cssParts.append(mod.css)
        }
        let combinedCSS = cssParts.joined(separator: "\n")
        let cssLiteral = jsString(combinedCSS)
        let jsBody = mod.js.trimmed
        var source = """
        (function () {
          var css = \(cssLiteral);
          if (css) {
            var id = '__tuff_site_mod_' + \(jsString(mod.host));
            var el = document.getElementById(id);
            if (!el) {
              el = document.createElement('style');
              el.id = id;
              (document.head || document.documentElement).appendChild(el);
            }
            el.textContent = css;
          }
        """
        if !jsBody.isEmpty {
            source += "\n  try {\n\(jsBody)\n  } catch (e) {}\n"
        }
        source += "})();"
        return source
    }

    /// Launches the interactive element zapper in `tab`. Clicking an element hides it immediately
    /// and saves its selector as a persistent per-site cosmetic rule.
    func startZapper(in tab: Tab) {
        guard let webView = tab.webView, tab.isAwake else { return }
        webView.evaluateJavaScript(Self.zapperScript, in: nil, in: WebEngine.scriptWorld) { _ in }
    }

    private static func jsString(_ value: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [value])
        let arr = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(arr.dropFirst().dropLast())
    }

    // MARK: Message Handler

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let webView = message.webView as? TuffWebView, let tab = webView.tab,
                  let body = message.body as? [String: Any],
                  body["type"] as? String == "zap",
                  let selector = body["selector"] as? String, !selector.trimmed.isEmpty else { return }
            let host = message.frameInfo.securityOrigin.host
            guard !host.isEmpty else { return }
            SiteMods.shared.addZappedSelector(selector, forHost: host)
            let display = SiteMods.normalizeHost(host) ?? host
            tab.browser?.show(Toast(symbol: "dot.circle.and.pointer.arrow", text: "Element hidden on \(display)"))
        }
    }

    private static let zapperScript = #"""
    (function () {
      if (window.__tuffZapperCancel) { window.__tuffZapperCancel(); return; }
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffSiteMod;
      if (!bridge) return;

      var box = document.createElement('div');
      box.style.cssText = 'position:fixed;pointer-events:none;z-index:2147483646;border:2px solid #ff453a;background:rgba(255,69,58,0.16);border-radius:4px;transition:all 40ms ease;display:none;';
      var banner = document.createElement('div');
      banner.textContent = 'Click an element to hide it · Press Esc to cancel';
      banner.style.cssText = 'position:fixed;top:14px;left:50%;transform:translateX(-50%);z-index:2147483647;background:rgba(24,24,28,0.92);color:#fff;font:500 12.5px -apple-system,system-ui,sans-serif;padding:7px 14px;border-radius:999px;box-shadow:0 4px 16px rgba(0,0,0,0.3);pointer-events:none;';
      (document.documentElement || document.body).appendChild(box);
      (document.documentElement || document.body).appendChild(banner);

      var current = null;
      function cssEscape(s) {
        if (window.CSS && CSS.escape) return CSS.escape(s);
        return s.replace(/([^\w-])/g, '\\$1');
      }
      function selectorFor(el) {
        if (!el || el.nodeType !== 1) return '';
        if (el.id) {
          var byID = '#' + cssEscape(el.id);
          try { if (document.querySelectorAll(byID).length === 1) return byID; } catch (e) {}
        }
        var parts = [];
        var node = el;
        while (node && node.nodeType === 1 && node !== document.documentElement && parts.length < 5) {
          var seg = node.tagName.toLowerCase();
          if (node.id) {
            seg = '#' + cssEscape(node.id);
            parts.unshift(seg);
            break;
          }
          var cls = Array.prototype.slice.call(node.classList || []).filter(function (c) {
            return c && c.length < 40 && !/^\d/.test(c);
          }).slice(0, 2);
          if (cls.length) seg += '.' + cls.map(cssEscape).join('.');
          if (node.parentElement) {
            var siblings = Array.prototype.filter.call(node.parentElement.children, function (c) { return c.tagName === node.tagName; });
            if (siblings.length > 1) {
              seg += ':nth-of-type(' + (siblings.indexOf(node) + 1) + ')';
            }
          }
          parts.unshift(seg);
          var candidate = parts.join(' > ');
          try { if (document.querySelectorAll(candidate).length === 1) return candidate; } catch (e) {}
          node = node.parentElement;
        }
        return parts.join(' > ');
      }

      function onMove(e) {
        var el = document.elementFromPoint(e.clientX, e.clientY);
        if (!el || el === box || el === banner || el === document.documentElement || el === document.body) {
          box.style.display = 'none';
          current = null;
          return;
        }
        current = el;
        var r = el.getBoundingClientRect();
        box.style.display = 'block';
        box.style.left = r.left + 'px';
        box.style.top = r.top + 'px';
        box.style.width = r.width + 'px';
        box.style.height = r.height + 'px';
      }
      function onClick(e) {
        e.preventDefault();
        e.stopPropagation();
        var el = current || document.elementFromPoint(e.clientX, e.clientY);
        cleanup();
        if (!el || el === document.documentElement || el === document.body) return;
        var sel = selectorFor(el);
        el.style.setProperty('display', 'none', 'important');
        if (sel) { try { bridge.postMessage({ type: 'zap', selector: sel }); } catch (err) {} }
      }
      function onKey(e) {
        if (e.key === 'Escape') {
          e.preventDefault();
          e.stopPropagation();
          cleanup();
        }
      }
      function cleanup() {
        document.removeEventListener('mousemove', onMove, true);
        document.removeEventListener('click', onClick, true);
        document.removeEventListener('keydown', onKey, true);
        if (box.parentNode) box.parentNode.removeChild(box);
        if (banner.parentNode) banner.parentNode.removeChild(banner);
        delete window.__tuffZapperCancel;
      }
      window.__tuffZapperCancel = cleanup;
      document.addEventListener('mousemove', onMove, true);
      document.addEventListener('click', onClick, true);
      document.addEventListener('keydown', onKey, true);
    })();
    """#
}
