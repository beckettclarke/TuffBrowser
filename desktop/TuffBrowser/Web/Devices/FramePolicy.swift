import WebKit

/// Which frames may use a feature WebKit doesn't have, by the rules of Permissions Policy, as Chrome applies them.
///
/// The features here are a page's own unless it says otherwise: a frame from the same site has them, one from
/// another site only with `allow="usb"` on its iframe, and a page can turn one off, for itself and everything in it,
/// with a `Permissions-Policy` header. A frame's own word can't be taken for any of it, so Tuff works it out from
/// WebKit's frame tree, the headers, and what the frame around it says of its iframe.
@MainActor
enum FramePolicy {
    enum Entry: Equatable { case any, own, source, origin(String) }
    typealias Allowlist = [Entry]

    /// The page's own site when the frame may use `feature`; nil when it may not.
    static func site(allowing feature: String, in frame: WKFrameInfo, of webView: WKWebView, _ answer: @escaping (WKSecurityOrigin?) -> Void) {
        webView.framePath(to: frame) { path in
            let steps = path ?? (frame.isMainFrame ? [WKWebView.FrameStep(frame: frame, index: 0, children: 0)] : nil)
            guard let steps else { return answer(nil) }
            Task { @MainActor in
                answer(await allows(feature, steps, in: webView) ? steps[0].frame.securityOrigin : nil)
            }
        }
    }

    private static func allows(_ feature: String, _ path: [WKWebView.FrameStep], in webView: WKWebView) async -> Bool {
        for (step, next) in zip(path, path.dropFirst().map(Optional.some) + [nil]) {
            let origin = step.frame.securityOrigin.webOrigin
            guard isSecure(step.frame.securityOrigin) else { return false }
            let said = try? await webView.callAsyncJavaScript(
                question, arguments: ["index": next?.index ?? -1, "count": step.children], in: step.frame, contentWorld: WebEngine.scriptWorld
            ) as? [String: Any]
            guard let said else { return false }
            let declared = (said["urls"] as? [String] ?? []).lazy.compactMap { headers.object(forKey: webView)?.lists[page($0)]?[feature] }.first
            guard let next else {
                // Leaf frame: its own origin must be allowed by its Permissions-Policy header.
                if let declared, !matches(declared, origin, own: origin) { return false }
                return true
            }
            // Ancestor frame: must allow delegating to `child` (an ancestor can disable itself
            // while delegating to a specific child origin, e.g. `usb=("https://child.example")`).
            let child = next.frame.securityOrigin.webOrigin
            if let declared, !matches(declared, child, own: origin) { return false }
            // Fail closed if the iframe element could not be inspected (e.g. closed shadow root).
            guard said["found"] as? Bool == true else { return false }
            if let allowed = attribute(said["allow"] as? String ?? "")[feature] {
                let source = (said["source"] as? String).flatMap { URL(string: $0)?.webOrigin }
                guard matches(allowed, child, own: origin, source: source ?? origin) else { return false }
            } else if child != origin {
                return false
            }
        }
        return false
    }

    /// The web over https, this Mac itself (including `*.localhost`), or an extension's own pages.
    static func isSecure(_ origin: WKSecurityOrigin) -> Bool {
        let scheme = origin.protocol.lowercased()
        if scheme == "https" || scheme.hasSuffix("-extension") { return true }
        guard scheme == "http" else { return false }
        let host = origin.host.lowercased()
        return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// Asked of each frame on the way down: where it was loaded from (its address may have changed
    /// since), and the iframe the next one is in (including inside open shadow roots).
    private static let question = """
    const loaded = performance.getEntriesByType('navigation')[0];
    const said = { urls: [document.URL].concat(loaded ? [loaded.name] : []) };
    if (index < 0 || window.length !== count) return said;
    const inside = window[index];
    const find = root => {
      for (const f of root.querySelectorAll('iframe, frame')) if (f.contentWindow === inside) return f;
      for (const el of root.querySelectorAll('*')) if (el.shadowRoot) { const hit = find(el.shadowRoot); if (hit) return hit; }
      return null;
    };
    const frame = find(document);
    if (frame) { said.found = true; said.allow = frame.getAttribute('allow') || ''; said.source = frame.hasAttribute('srcdoc') ? '' : frame.src; }
    return said;
    """

    // MARK: Headers

    private static let features: Set<String> = ["serial", "hid", "usb", "bluetooth", "midi"]
    private final class Headers { var lists: [String: [String: Allowlist]] = [:] }
    private static let headers = NSMapTable<WKWebView, Headers>.weakToStrongObjects()

    /// Remembers what a page or frame about to show allows.
    static func note(_ response: URLResponse, in webView: WKWebView) {
        guard let http = response as? HTTPURLResponse, let url = http.url else { return }
        var lists = http.value(forHTTPHeaderField: "Feature-Policy").map { attribute($0, isHeader: true) } ?? [:]
        lists.merge(http.value(forHTTPHeaderField: "Permissions-Policy").map(header) ?? [:]) { $1 }
        let known = headers.object(forKey: webView)
        guard !lists.isEmpty else {
            known?.lists[page(url.absoluteString)] = nil
            return
        }
        let kept = known ?? Headers()
        if kept.lists.count > 500 { kept.lists = [:] }
        kept.lists[page(url.absoluteString)] = lists
        headers.setObject(kept, forKey: webView)
    }

    private static func page(_ address: String) -> String { String(address.prefix { $0 != "#" }) }

    /// `usb=(), serial=(self "https://a.example"), hid=*`
    static func header(_ text: String) -> [String: Allowlist] {
        var lists: [String: Allowlist] = [:]
        for part in split(text, at: ",") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            let name = part[..<equals].trimmingCharacters(in: .whitespaces)
            guard features.contains(name) else { continue }
            let value = (split(String(part[part.index(after: equals)...]), at: ";").first ?? "").trimmingCharacters(in: .whitespaces)
            let words = value.hasPrefix("(") ? value.dropFirst().prefix { $0 != ")" }.split(separator: " ").map(String.init) : [value]
            lists[name] = words.compactMap { word in
                switch word {
                case "*": .any
                case "self": .own
                default: word.hasPrefix("\"") ? URL(string: word.trimmingCharacters(in: ["\""]))?.webOrigin.map(Entry.origin) : nil
                }
            }
        }
        return lists
    }

    /// `usb; serial 'self' https://a.example; hid *`: an iframe's `allow`, and the older header.
    static func attribute(_ text: String, isHeader: Bool = false) -> [String: Allowlist] {
        var lists: [String: Allowlist] = [:]
        for part in text.split(whereSeparator: { $0 == ";" || (isHeader && $0 == ",") }) {
            let words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let name = words.first?.lowercased(), features.contains(name), lists[name] == nil else { continue }
            lists[name] = words.count == 1 ? [isHeader ? .own : .source] : words.dropFirst().compactMap { word in
                switch word.lowercased() {
                case "*": .any
                case "'self'": .own
                case "'src'": .source
                case "'none'": nil
                default: URL(string: word)?.webOrigin.map(Entry.origin)
                }
            }
        }
        return lists
    }

    static func matches(_ list: Allowlist, _ origin: String, own: String, source: String? = nil) -> Bool {
        list.contains { entry in
            switch entry {
            case .any: return true
            case .own: return origin == own
            case .source: return origin == source
            case .origin(let allowed):
                guard let star = allowed.range(of: "://*.") else { return origin == allowed }
                // https://*.example.com: what is under it, not itself.
                let start = allowed[..<star.lowerBound] + "://", end = "." + allowed[star.upperBound...]
                return origin.hasPrefix(start) && origin.hasSuffix(end) && origin.count > start.count + end.count
            }
        }
    }

    /// Splits outside of brackets and quotes.
    private static func split(_ text: String, at separator: Character) -> [String] {
        var parts = [""], depth = 0, quoted = false
        for character in text {
            switch character {
            case "\"": quoted.toggle()
            case "(" where !quoted: depth += 1
            case ")" where !quoted: depth -= 1
            case separator where !quoted && depth <= 0:
                parts.append("")
                continue
            default: break
            }
            parts[parts.count - 1].append(character)
        }
        return parts
    }
}

extension WKWebView {
    /// A frame on the way from the page to one inside it.
    struct FrameStep {
        let frame: WKFrameInfo
        /// Which of its parent's frames it is.
        let index: Int
        /// How many it has itself.
        let children: Int
    }

    /// The page, the frames around `frame` and `frame` itself, from the outside in (WebKit's private
    /// `_frames:`). Nil when that isn't there or the frame is gone.
    func framePath(to frame: WKFrameInfo, _ completion: @escaping ([FrameStep]?) -> Void) {
        func number(_ frame: WKFrameInfo) -> UInt64? {
            guard frame.responds(to: NSSelectorFromString("_handle")), let handle = frame.value(forKey: "_handle") as? NSObject,
                  handle.responds(to: NSSelectorFromString("frameID")) else { return nil }
            return (handle.value(forKey: "frameID") as? NSNumber)?.uint64Value
        }
        guard let goal = number(frame) else { return completion(nil) }
        frameTree { root in
            func path(_ node: AnyObject, _ index: Int) -> [FrameStep]? {
                guard let info = node.value(forKey: "info") as? WKFrameInfo else { return nil }
                let children = node.value(forKey: "childFrames") as? [AnyObject] ?? []
                let step = FrameStep(frame: info, index: index, children: children.count)
                if number(info) == goal { return [step] }
                for (index, child) in children.enumerated() {
                    if let rest = path(child, index) { return [step] + rest }
                }
                return nil
            }
            completion(root.flatMap { path($0, 0) })
        }
    }
}
