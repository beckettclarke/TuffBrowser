import AppKit
import CryptoKit
import ImageIO
import Observation
import WebKit

// MARK: - Favicons

/// Site icons, cached in memory and on disk.
///
/// An icon is kept under the address it was downloaded from, since one host can serve pages
/// with different icons (Google Docs, Sheets and Slides all live on docs.google.com), and also
/// under its site (host and port: apps on one home server differ by port), as the site's most
/// recent icon. Which icon each page and each section of a site (its first path segment:
/// /document vs /presentation) showed last is kept in `pages.json`, so a page that hasn't
/// loaded (a restored tab, a History row, a suggestion) shows its own icon, not the site's latest.
final class FaviconStore {
    static let shared = FaviconStore()

    private let memory = NSCache<NSString, NSImage>()
    private let pageMemory = NSCache<NSString, NSString>()
    private let dataURLMemory = NSCache<NSString, NSString>()
    private let queue = DispatchQueue(label: "tuff.favicon-store", qos: .utility)
    /// When each icon was last fetched this run, so every page load on a site doesn't
    /// download its icon again.
    private var fetched: [String: Date] = [:]
    /// When a page's declared icon failed and fell back to another candidate (e.g. /favicon.ico),
    /// maps the declared key to the candidate URL that actually loaded.
    private var resolvedURLs: [String: URL] = [:]
    /// How long an icon is trusted before a page load checks for a new one.
    private static let refreshAfter: TimeInterval = 24 * 3600
    /// Largest data: favicon URL surfaced to extensions (larger ones aren't shipped over IPC).
    static let maxDataURLBytes = 65_536
    /// Largest cached PNG converted to a data: fallback when no icon URL was recorded yet.
    private static let maxFallbackPNGBytes = 32_768
    private let dir: URL
    private let session: URLSession

    init(directory: URL = Paths.caches.appendingPathComponent("favicons", isDirectory: true)) {
        dir = directory
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        session = URLSession(configuration: config)
        memory.countLimit = 400
        memory.totalCostLimit = 16 * 1024 * 1024
        dataURLMemory.countLimit = 256
        queue.async {
            try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true)
            self.loadPages()
        }
    }

    /// Drops decoded favicons from memory under memory pressure; disk files stay intact.
    func trimMemory() {
        memory.removeAllObjects()
        pageMemory.removeAllObjects()
        dataURLMemory.removeAllObjects()
    }

    /// Page / section key → the icon key it showed last (`pages.json`).
    private var pages: [String: PageIcon] = [:]
    private var pagesLoaded = false
    private var pagesSave: DispatchWorkItem?
    private static let pageLimit = 4000

    private struct PageIcon: Codable {
        var icon: String
        var used: Date
    }

    /// The site an icon belongs to: the host, plus the port when the address names one
    /// (umbrel.local:7878 and umbrel.local:8080 are different apps).
    static func siteKey(for url: URL) -> String? {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        return host.lowercased() + (url.port.map { ":\($0)" } ?? "")
    }

    private func key(for url: URL) -> String? { Self.siteKey(for: url) }

    /// The host alone, which the History page asks by (`cachedIconFile(forHost:)`).
    private func bareHostKey(for url: URL) -> String? {
        guard url.port != nil, let host = url.host(percentEncoded: false), !host.isEmpty else { return nil }
        return host.lowercased()
    }

    /// The page itself (no query or fragment) and its section (first path segment), most
    /// specific first.
    private func pageKeys(for url: URL) -> [String] {
        guard let site = key(for: url), url.scheme == "http" || url.scheme == "https" else { return [] }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = parts.first else { return [] }
        var keys: [String] = []
        if parts.count > 1 || url.path.hasSuffix("/") { keys.append("page:" + site + url.path) }
        keys.append("section:" + site + "/" + first)
        return keys
    }

    /// The cache key for one icon file, by its address.
    private func key(forIcon url: URL) -> String { "icon:" + url.absoluteString }

    private func file(for key: String) -> URL {
        // Icon addresses can be long and full of query strings: named by their hash.
        if key.hasPrefix("icon:") {
            let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return dir.appendingPathComponent("icon-" + digest + ".png")
        }
        let safe = key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return dir.appendingPathComponent(safe + ".png")
    }

    /// The cached icon file for a host, if there is one: already a PNG, so it can be served as is.
    func cachedIconFile(forHost host: String) -> URL? {
        let key = host.lowercased()
        guard !key.isEmpty else { return nil }
        let file = file(for: key)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Memory-only lookup. Disk hydration is available through `cachedIconAsync`.
    func cachedIcon(for url: URL) -> NSImage? {
        pageIcon(for: url) ?? key(for: url).flatMap { memory.object(forKey: $0 as NSString) }
    }

    func cachedIconAsync(for url: URL, completion: @escaping (NSImage?) -> Void) {
        queue.async {
            self.loadPages()
            let image = self.resolveCachedIconOnQueue(for: url)
            DispatchQueue.main.async { completion(image) }
        }
    }

    /// Resolves cached favicons for a batch of URLs in one background pass and delivers the
    /// result in a single main-thread callback (avoids N separate hops/redraws at launch).
    func cachedIconsBatch(for urls: [URL], completion: @escaping ([URL: NSImage]) -> Void) {
        var unique: [URL] = []
        var seen = Set<URL>()
        for url in urls where seen.insert(url).inserted {
            unique.append(url)
        }
        guard !unique.isEmpty else {
            DispatchQueue.main.async { completion([:]) }
            return
        }
        queue.async {
            self.loadPages()
            var resolved: [URL: NSImage] = [:]
            resolved.reserveCapacity(unique.count)
            for url in unique {
                if let img = self.resolveCachedIconOnQueue(for: url) {
                    resolved[url] = img
                }
            }
            DispatchQueue.main.async { completion(resolved) }
        }
    }

    private func resolveCachedIconOnQueue(for url: URL) -> NSImage? {
        for pageKey in pageKeys(for: url) {
            if let entry = pages[pageKey], let found = image(forKey: entry.icon) {
                return found
            }
        }
        if let site = key(for: url) { return image(forKey: site) }
        return nil
    }

    /// The page-specific icon already present in memory; never touches disk.
    func pageIcon(for url: URL) -> NSImage? {
        for key in pageKeys(for: url) {
            if let iconKey = pageMemory.object(forKey: key as NSString),
               let image = memory.object(forKey: iconKey) { return image }
        }
        return nil
    }

    private var pagesFile: URL { dir.appendingPathComponent("pages.json") }

    private func loadPages() {
        guard !pagesLoaded else { return }
        pagesLoaded = true
        guard let data = try? Data(contentsOf: pagesFile),
              let saved = try? JSONDecoder().decode([String: PageIcon].self, from: data) else { return }
        pages.merge(saved) { current, _ in current }
        for (key, entry) in saved { pageMemory.setObject(entry.icon as NSString, forKey: key as NSString) }
    }

    /// Whether `url` is a favicon URL safe and small enough to expose to extensions as `favIconUrl`.
    static func usableFavIconURL(_ url: URL?) -> URL? {
        guard let url, usableFavIconURLString(url.absoluteString) != nil else { return nil }
        return url
    }

    static func usableFavIconURLString(_ raw: String) -> String? {
        guard !raw.isEmpty, let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            return raw
        case "data":
            return raw.utf8.count <= maxDataURLBytes ? raw : nil
        default:
            return nil
        }
    }

    /// Extracts the underlying icon URL from a `"icon:<url>"` cache key.
    private static func iconURLString(fromIconKey iconKey: String) -> String? {
        guard iconKey.hasPrefix("icon:") else { return nil }
        return usableFavIconURLString(String(iconKey.dropFirst("icon:".count)))
    }

    /// The page-specific icon URL already present in memory; never touches disk.
    func cachedPageIconURL(for url: URL) -> URL? {
        for key in pageKeys(for: url) {
            if let iconKey = pageMemory.object(forKey: key as NSString) as String?,
               let raw = Self.iconURLString(fromIconKey: iconKey),
               let iconURL = URL(string: raw) {
                return iconURL
            }
        }
        return nil
    }

    /// Resolves cached favicon URLs for a batch of page URLs in one background pass.
    /// Prefers the recorded page/section/site icon URL from `pages.json`, falling back to a
    /// `data:image/png;base64,...` URI from the cached host PNG when no URL was recorded yet.
    func cachedIconURLsBatch(for urls: [URL], completion: @escaping ([URL: String]) -> Void) {
        var unique: [URL] = []
        var seen = Set<URL>()
        for url in urls where seen.insert(url).inserted {
            unique.append(url)
        }
        guard !unique.isEmpty else {
            DispatchQueue.main.async { completion([:]) }
            return
        }
        queue.async {
            self.loadPages()
            var resolved: [URL: String] = [:]
            resolved.reserveCapacity(unique.count)
            for url in unique {
                if let iconURL = self.resolveCachedIconURLOnQueue(for: url) {
                    resolved[url] = iconURL
                }
            }
            DispatchQueue.main.async { completion(resolved) }
        }
    }

    private func resolveCachedIconURLOnQueue(for url: URL) -> String? {
        guard url.scheme == "http" || url.scheme == "https" else { return nil }
        for pageKey in pageKeys(for: url) {
            if let entry = pages[pageKey], let iconURL = Self.iconURLString(fromIconKey: entry.icon) {
                return iconURL
            }
        }
        if let site = key(for: url) {
            if let entry = pages["site:" + site], let iconURL = Self.iconURLString(fromIconKey: entry.icon) {
                return iconURL
            }
            if let dataURL = dataURLOnQueue(forSite: site) {
                return dataURL
            }
        }
        return nil
    }

    private func dataURLOnQueue(forSite site: String) -> String? {
        if let cached = dataURLMemory.object(forKey: site as NSString) { return cached as String }
        let path = file(for: site)
        guard let data = try? Data(contentsOf: path), !data.isEmpty, data.count <= Self.maxFallbackPNGBytes else { return nil }
        let dataURL = "data:image/png;base64," + data.base64EncodedString()
        dataURLMemory.setObject(dataURL as NSString, forKey: site as NSString)
        return dataURL
    }

    /// Notes which icon a page showed (not in Incognito: nothing about its pages is kept).
    func recordIconURL(_ iconURL: URL, for pageURL: URL, persist: Bool = true) {
        guard Self.usableFavIconURL(iconURL) != nil else { return }
        note(icon: key(forIcon: iconURL), for: pageURL, persist: persist)
    }

    /// Notes which icon a page showed (not in Incognito: nothing about its pages is kept).
    private func note(icon iconKey: String, for pageURL: URL?, persist: Bool) {
        guard persist, let pageURL else { return }
        var keys = pageKeys(for: pageURL)
        if let site = key(for: pageURL), pageURL.scheme == "http" || pageURL.scheme == "https" {
            keys.append("site:" + site)
        }
        guard !keys.isEmpty else { return }
        queue.async {
            self.loadPages()
            let now = Date()
            var changed = false
            for key in keys {
                if self.pages[key]?.icon != iconKey { changed = true }
                self.pages[key] = PageIcon(icon: iconKey, used: now)
                self.pageMemory.setObject(iconKey as NSString, forKey: key as NSString)
            }
            if self.pages.count > Self.pageLimit {
                let drop = self.pages.sorted { $0.value.used < $1.value.used }.prefix(self.pages.count - Self.pageLimit * 3 / 4)
                for item in drop {
                    self.pages.removeValue(forKey: item.key)
                    self.pageMemory.removeObject(forKey: item.key as NSString)
                }
                changed = true
            }
            guard changed else { return }
            self.pagesSave?.cancel()
            let snapshot = self.pages
            let work = DispatchWorkItem {
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? data.write(to: self.pagesFile, options: .atomic)
            }
            self.pagesSave = work
            self.queue.asyncAfter(deadline: .now() + 2, execute: work)
        }
    }

    private func image(forKey key: String) -> NSImage? {
        if let image = memory.object(forKey: key as NSString) { return image }
        if let image = NSImage(contentsOf: file(for: key)) {
            memory.setObject(image, forKey: key as NSString, cost: 64 * 64 * 4)
            return image
        }
        return nil
    }

    private static let iconScript = """
    (function () {
      var links = [].slice.call(document.querySelectorAll('link[rel~="icon"], link[rel="apple-touch-icon"], link[rel="apple-touch-icon-precomposed"]'));
      var best = null, bestScore = -1;
      links.forEach(function (el) {
        if (!el.href) return;
        var size = 0, m = ((el.getAttribute('sizes') || '')).match(/(\\d+)x/);
        if (m) size = parseInt(m[1], 10);
        if (!size && /apple-touch-icon/.test(el.rel)) size = 180;
        if (!size) size = 16;
        var score = size > 256 ? 1 : size;
        if (/svg/.test(el.type || '') || /\\.svg(\\?|$)/.test(el.href)) score = 2;
        if (score > bestScore) { best = el.href; bestScore = score; }
      });
      return { href: best, ua: navigator.userAgent };
    })()
    """

    /// How an icon is requested: as the page that shows it, with its profile's cookies (so icons
    /// behind a sign-in load, and one profile's cookies never go out for another's page).
    struct RequestContext {
        var cookieStore: WKHTTPCookieStore?
        var userAgent: String?
        var referrer: URL?
        /// Global Privacy Control was on for the page: its icon's request carries it too.
        var globalPrivacyControl = false

        init(webView: WKWebView, userAgent: String? = nil) {
            cookieStore = webView.configuration.websiteDataStore.httpCookieStore
            self.userAgent = userAgent ?? webView.customUserAgent.flatMap { $0.isEmpty ? nil : $0 }
            referrer = webView.url
            globalPrivacyControl = GlobalPrivacyControl.isOn
        }

        init() {}
    }

    /// Finds the page's declared icon (falling back to /favicon.ico), downloads and caches it.
    /// `persist: false` (Incognito) keeps the icon in memory only, for this run of the app.
    func fetchIcon(from webView: WKWebView, persist: Bool = true, completion: @escaping (NSImage?, URL?) -> Void) {
        guard let pageURL = webView.url, let hostKey = key(for: pageURL),
              pageURL.scheme == "http" || pageURL.scheme == "https" else {
            completion(nil, nil)
            return
        }
        // Which icon the page declares is asked every time (it's cheap); the download is what
        // the cache saves.
        webView.evaluateJavaScript(Self.iconScript) { [weak self, weak webView] result, _ in
            guard let self, let webView else { return }
            let info = result as? [String: Any]
            let context = RequestContext(webView: webView, userAgent: info?["ua"] as? String)
            var candidates: [URL] = []
            if let s = info?["href"] as? String, let u = URL(string: s) { candidates.append(u) }
            if let fallback = URL(string: "/favicon.ico", relativeTo: pageURL)?.absoluteURL { candidates.append(fallback) }
            guard let first = candidates.first else { return completion(nil, nil) }
            let iconKey = self.key(forIcon: first)
            self.freshIcon(for: iconKey, persist: persist) { image in
                if let image {
                    let resolved = self.resolvedURLs[iconKey] ?? first
                    let noteKey = self.key(forIcon: resolved)
                    self.remember(image, as: hostKey, page: pageURL)
                    self.note(icon: noteKey, for: pageURL, persist: persist)
                    completion(image, resolved)
                } else {
                    self.download(candidates, key: iconKey, hostKey: hostKey, page: pageURL, persist: persist, context: context, completion: completion)
                }
            }
        }
    }

    /// An icon a page switched to after loading (`LiveFavicon`). A data: icon is drawn by the
    /// page, often many times a second (a game, an unread count), so it's shown as it is and
    /// not cached; one at an address goes through the cache like a load-time icon.
    func icon(at iconURL: URL, pageURL: URL, persist: Bool, context: RequestContext, completion: @escaping (NSImage?) -> Void) {
        guard let hostKey = key(for: pageURL) else { return completion(nil) }
        switch iconURL.scheme?.lowercased() {
        case "data":
            queue.async {
                guard let data = try? Data(contentsOf: iconURL), let image = NSImage(data: data),
                      image.isValid, image.size.width > 0 else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                let pixels = image.representations.first.map { CGFloat($0.pixelsWide) } ?? image.size.width
                guard let (small, _) = Self.process(image, smooth: pixels <= 0 || pixels >= 64) else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                DispatchQueue.main.async { completion(small) }
            }
        case "http", "https":
            let iconKey = key(forIcon: iconURL)
            freshIcon(for: iconKey, persist: persist) { image in
                if let image {
                    self.remember(image, as: hostKey, page: pageURL)
                    self.note(icon: iconKey, for: pageURL, persist: persist)
                    completion(image)
                } else {
                    self.download([iconURL], key: iconKey, hostKey: hostKey, page: pageURL, persist: persist, context: context) { image, _ in
                        completion(image)
                    }
                }
            }
        default:
            completion(nil)
        }
    }

    /// The cached icon for a site not open in any tab, else its /favicon.ico, downloaded and
    /// cached (the command bar's bang chip uses it).
    func icon(forHost host: String, completion: @escaping (NSImage?) -> Void) {
        let key = host.lowercased()
        guard !key.isEmpty, let site = URL(string: "https://" + key) else { return completion(nil) }
        cachedIconAsync(for: site) { [weak self] image in
            if let image { return completion(image) }
            guard let self, let url = URL(string: "https://\(key)/favicon.ico") else { return completion(nil) }
            self.download([url], key: key, hostKey: nil, page: nil, persist: true, context: RequestContext()) { image, _ in
                completion(image)
            }
        }
    }

    /// The cached icon when it is recent enough not to fetch again: fetched earlier this run,
    /// or (outside Incognito) saved to disk within `refreshAfter`.
    private func freshIcon(for key: String, persist: Bool, completion: @escaping (NSImage?) -> Void) {
        let now = Date()
        if let date = fetched[key], now.timeIntervalSince(date) < Self.refreshAfter,
           let image = memory.object(forKey: key as NSString) {
            completion(image)
            return
        }
        queue.async {
            var image: NSImage?
            if persist, let modified = try? self.file(for: key).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(modified) < Self.refreshAfter {
                image = self.image(forKey: key)
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private func download(
        _ candidates: [URL], key: String, hostKey: String?, page: URL?, persist: Bool, context: RequestContext,
        includeCookies: Bool = false, completion: @escaping (NSImage?, URL?) -> Void
    ) {
        guard let url = candidates.first else {
            DispatchQueue.main.async { completion(nil, nil) }
            return
        }
        let rest = Array(candidates.dropFirst())
        if url.scheme == "data" {
            queue.async {
                if let data = try? Data(contentsOf: url), let image = NSImage(data: data), image.isValid {
                    self.store(image, key: key, resolvedURL: url, hostKey: hostKey, page: page, persist: persist, completion: completion)
                } else {
                    self.download(rest, key: key, hostKey: hostKey, page: page, persist: persist, context: context, completion: completion)
                }
            }
            return
        }
        request(for: url, context: context, includeCookies: includeCookies) { [weak self] request in
            guard let self else { return }
            self.session.dataTask(with: request) { [weak self] data, response, _ in
                guard let self else { return }
                let http = response as? HTTPURLResponse
                let ok = http.map { (200..<300).contains($0.statusCode) } ?? false
                if ok, let data, let image = NSImage(data: data), image.isValid, image.size.width > 0 {
                    self.store(image, key: key, resolvedURL: url, hostKey: hostKey, page: page, persist: persist, completion: completion)
                } else if !includeCookies, context.cookieStore != nil, http?.statusCode == 401 || http?.statusCode == 403 {
                    self.download([url] + rest, key: key, hostKey: hostKey, page: page, persist: persist, context: context, includeCookies: true, completion: completion)
                } else {
                    self.download(rest, key: key, hostKey: hostKey, page: page, persist: persist, context: context, completion: completion)
                }
            }.resume()
        }
    }

    /// The icon request, carrying the cookies the page's profile holds for the icon's address.
    /// The session itself keeps no cookies (it is ephemeral and never stores any it is sent).
    private func request(for url: URL, context: RequestContext, includeCookies: Bool, completion: @escaping (URLRequest) -> Void) {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        if let userAgent = context.userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        // As a page would by default (strict-origin-when-cross-origin, kept to the origin here):
        // never from https to http.
        if let referrer = context.referrer, !(referrer.scheme == "https" && url.scheme == "http"),
           let scheme = referrer.scheme, let host = referrer.host(percentEncoded: true) {
            let port = referrer.port.map { ":\($0)" } ?? ""
            request.setValue("\(scheme)://\(host)\(port)/", forHTTPHeaderField: "Referer")
        }
        request.setValue("image/avif,image/webp,image/png,image/svg+xml,image/*;q=0.8,*/*;q=0.5", forHTTPHeaderField: "Accept")
        if context.globalPrivacyControl { request.setValue("1", forHTTPHeaderField: "Sec-GPC") }
        guard includeCookies, let store = context.cookieStore else { return completion(request) }
        store.getAllCookies { cookies in
            let matching = Self.cookies(cookies, for: url)
            for (field, value) in HTTPCookie.requestHeaderFields(with: matching) {
                request.setValue(value, forHTTPHeaderField: field)
            }
            completion(request)
        }
    }

    /// The cookies a browser would send with a request to `url` (RFC 6265 domain, path and
    /// secure matching, unexpired).
    static func cookies(_ cookies: [HTTPCookie], for url: URL, now: Date = Date()) -> [HTTPCookie] {
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        return cookies.filter { cookie in
            if let expires = cookie.expiresDate, expires <= now { return false }
            if cookie.isSecure && url.scheme?.lowercased() != "https" { return false }
            let domain = cookie.domain.lowercased()
            let domainOK: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                domainOK = host == bare || host.hasSuffix(domain)
            } else {
                domainOK = host == domain
            }
            guard domainOK else { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            if path == cookiePath { return true }
            guard path.hasPrefix(cookiePath) else { return false }
            return cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")
        }
    }

    private static func process(_ image: NSImage, smooth: Bool = true) -> (image: NSImage, png: Data)? {
        var rect = CGRect.zero
        guard let source = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let context = CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = smooth ? .high : .none
        context.draw(source, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (NSImage(cgImage: scaled, size: NSSize(width: 32, height: 32)), output as Data)
    }

    private func store(_ image: NSImage, key: String, resolvedURL: URL, hostKey: String?, page: URL?, persist: Bool, completion: @escaping (NSImage?, URL?) -> Void) {
        let noteKey = key.hasPrefix("icon:") ? self.key(forIcon: resolvedURL) : key
        queue.async {
            guard let (small, png) = Self.process(image) else {
                DispatchQueue.main.async { completion(nil, nil) }
                return
            }
            if persist {
                var files = [self.file(for: key)]
                if noteKey != key { files.append(self.file(for: noteKey)) }
                if let hostKey {
                    files.append(self.file(for: hostKey))
                    self.dataURLMemory.removeObject(forKey: hostKey as NSString)
                    if let bare = page.flatMap(self.bareHostKey(for:)) {
                        files.append(self.file(for: bare))
                        self.dataURLMemory.removeObject(forKey: bare as NSString)
                    }
                }
                for file in Set(files) { try? png.write(to: file, options: .atomic) }
            }
            DispatchQueue.main.async {
                self.memory.setObject(small, forKey: key as NSString, cost: 64 * 64 * 4)
                if noteKey != key {
                    self.memory.setObject(small, forKey: noteKey as NSString, cost: 64 * 64 * 4)
                    self.resolvedURLs[key] = resolvedURL
                }
                self.fetched[key] = Date()
                if self.fetched.count > 1000 {
                    self.fetched = self.fetched.filter { Date().timeIntervalSince($0.value) < Self.refreshAfter }
                }
                if let hostKey {
                    self.remember(small, as: hostKey, page: page)
                    self.note(icon: noteKey, for: page, persist: persist)
                }
                completion(small, resolvedURL)
            }
        }
    }

    /// Makes an icon its site's latest in memory. Disk aliases are written once by `store`.
    private func remember(_ image: NSImage, as hostKey: String, page: URL?) {
        for key in [hostKey] + (page.flatMap(bareHostKey(for:)).map { [$0] } ?? []) {
            if memory.object(forKey: key as NSString) === image { continue }
            memory.setObject(image, forKey: key as NSString, cost: 64 * 64 * 4)
        }
    }
}

// MARK: - Downloads

enum DownloadConflictAction: String {
    case uniquify, overwrite, prompt
}

@Observable
final class DownloadItem: Identifiable {
    enum State: Equatable { case running, finished, failed(String) }

    let id = UUID()
    var filename: String
    var destination: URL?
    var fraction: Double = 0
    var state: State = .running
    /// `chrome.downloads` integer id, when an extension started this download.
    var chromeID: Int?
    var url: URL?
    var bytesReceived: Int64 = 0
    var totalBytes: Int64 = -1
    /// Smoothed transfer rate, sampled once a second while running. `nil` until the first sample.
    var bytesPerSecond: Double?
    /// When bytes started flowing (reset once the destination is chosen), and when it finished.
    var startedAt = Date()
    var finishedAt: Date?
    /// Where this download goes: the Settings choice, a context menu item, or an extension.
    @ObservationIgnored var saveLocation: DownloadManager.SaveLocation = .settings
    @ObservationIgnored var requestedFilename: String?
    @ObservationIgnored var conflictAction = DownloadConflictAction.uniquify
    /// False when the request can't be repeated from its URL alone (an extension's POST or
    /// custom headers), so Retry doesn't send a different request.
    @ObservationIgnored var retryable = true
    /// The temporary file WebKit writes while replacing a file that is already there (WebKit
    /// won't overwrite); it takes the destination's place once the download has finished.
    @ObservationIgnored var partialFile: URL?
    /// The format to save the file in once it has arrived ("Download Image › JPEG").
    @ObservationIgnored var convertTo: ImageFormat?
    /// The unfinished download (what `resumeData` carries on from) is at `destination` itself,
    /// so clearing the entry may delete it. False for entries restored from older lists.
    @ObservationIgnored var incompleteAtDestination = true
    /// A multi-connection start waiting for its cookies (`startWithCookies`); a pause, cancel or
    /// newer start bumps `startGeneration` so that one never runs.
    @ObservationIgnored var startPending = false
    @ObservationIgnored var startGeneration = 0
    /// What WebKit kept of a stopped or failed download, so it can carry on where it left off.
    var resumeData: Data?
    /// From an Incognito window: never written to the saved downloads list.
    @ObservationIgnored var isPrivate = false
    /// The website data (cookies) the download was made with, for Retry.
    @ObservationIgnored weak var dataStore: WKWebsiteDataStore?
    /// The profile whose cookies it was made with, kept across relaunches so a retry uses them
    /// again. Nil for Incognito downloads and ones from older lists.
    @ObservationIgnored var profileID: UUID?
    @ObservationIgnored var lastSampleBytes: Int64 = 0
    @ObservationIgnored var lastSampleTime: Date?
    @ObservationIgnored var download: WKDownload?
    @ObservationIgnored var observation: NSKeyValueObservation?
    @ObservationIgnored var pendingProgress: (fraction: Double, received: Int64, total: Int64)?
    @ObservationIgnored var progressWork: DispatchWorkItem?
    @ObservationIgnored var lastProgressUpdate = Date.distantPast
    /// The multi-connection engine while it runs (`TurboDownloads`), and what it needs to
    /// carry on after a pause, a failure or a relaunch.
    @ObservationIgnored var transfer: HTTPTransfer?
    @ObservationIgnored var transferState: HTTPTransfer.State?
    /// WebKit's download, waiting on where to save while the engine checks that it can do it
    /// (`DownloadManager.takeOver`). Called with true WebKit carries on; with false it's called off.
    @ObservationIgnored var webKitHandoff: (download: WKDownload, carryOn: (Bool) -> Void)?
    /// Connections the engine has open right now.
    var connections = 0
    /// Latest segment map and server metadata pushed from `HTTPTransfer` so the downloads page
    /// never blocks the main thread waiting on the transfer queue.
    @ObservationIgnored var transferSegments: [[Int64]] = []
    @ObservationIgnored var transferAcceptsRanges = false
    @ObservationIgnored var transferETag: String?
    @ObservationIgnored var transferLastModified: String?

    init(filename: String) { self.filename = filename }
}

@Observable
final class DownloadManager: NSObject {
    static let shared = DownloadManager()

    var items: [DownloadItem] = []
    /// Bumped whenever a download starts, so the sidebar button can pulse. Incognito windows
    /// have their own, so a normal window's button doesn't react to an Incognito download.
    var pulse = 0
    var privatePulse = 0
    /// chrome.downloads ids — every download gets one, page- or extension-initiated.
    private var nextChromeID = 1
    func reserveChromeID() -> Int { let id = nextChromeID; nextChromeID += 1; return id }

    var activeCount: Int { items.filter { $0.state == .running }.count }

    var overallFraction: Double {
        let running = items.filter { $0.state == .running }
        guard !running.isEmpty else { return 0 }
        return running.map(\.fraction).reduce(0, +) / Double(running.count)
    }

    /// Combined speed of everything in flight, for the popover header.
    var totalBytesPerSecond: Double? {
        let speeds = items.filter { $0.state == .running }.compactMap(\.bytesPerSecond)
        return speeds.isEmpty ? nil : speeds.reduce(0, +)
    }

    // MARK: Per window

    /// What one kind of window lists: a normal window its own downloads, an Incognito window
    /// only Incognito ones (which never show in a normal window).
    func items(isPrivate: Bool) -> [DownloadItem] { items.filter { $0.isPrivate == isPrivate } }

    func activeCount(isPrivate: Bool) -> Int {
        items.filter { $0.isPrivate == isPrivate && $0.state == .running }.count
    }

    func overallFraction(isPrivate: Bool) -> Double {
        let running = items.filter { $0.isPrivate == isPrivate && $0.state == .running }
        guard !running.isEmpty else { return 0 }
        return running.map(\.fraction).reduce(0, +) / Double(running.count)
    }

    func totalBytesPerSecond(isPrivate: Bool) -> Double? {
        let speeds = items.filter { $0.isPrivate == isPrivate && $0.state == .running }.compactMap(\.bytesPerSecond)
        return speeds.isEmpty ? nil : speeds.reduce(0, +)
    }

    func pulse(isPrivate: Bool) -> Int { isPrivate ? privatePulse : pulse }

    func bumpPulse(isPrivate: Bool) {
        if isPrivate { privatePulse += 1 } else { pulse += 1 }
    }

    /// The browser window a download of this kind belongs to: the one in front if it is of
    /// that kind, else the main window (or, for Incognito, the front window anyway).
    static func window(isPrivate: Bool) -> BrowserState {
        let front = BrowserState.active
        if front.isPrivate == isPrivate { return front }
        return isPrivate ? (BrowserState.all.last { $0.isPrivate } ?? front) : .shared
    }

    /// Takes finished Incognito downloads off the list once the last Incognito window has
    /// closed (the files stay where they were saved). Ones still running stay until they end.
    func forgetPrivateItems() {
        items.removeAll { $0.isPrivate && $0.state != .running }
        releaseHelpers { !$0.isPersistent }
    }

    /// Samples every running download once a second. Runs only while something is downloading.
    @ObservationIgnored private var speedTimer: Timer?

    func startSpeedSamplingIfNeeded() { startSpeedSampling() }

    private func startSpeedSampling() {
        guard speedTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.sampleSpeeds() }
        RunLoop.main.add(timer, forMode: .common)
        speedTimer = timer
    }

    private func sampleSpeeds() {
        let running = items.filter { $0.state == .running }
        guard !running.isEmpty else {
            speedTimer?.invalidate()
            speedTimer = nil
            return
        }
        let now = Date()
        for item in running {
            defer {
                item.lastSampleTime = now
                item.lastSampleBytes = item.bytesReceived
            }
            guard let last = item.lastSampleTime else { continue }
            let elapsed = now.timeIntervalSince(last)
            guard elapsed > 0 else { continue }
            let instant = Double(max(0, item.bytesReceived - item.lastSampleBytes)) / elapsed
            // Exponential smoothing so the number doesn't jump around every second.
            item.bytesPerSecond = item.bytesPerSecond.map { $0 * 0.6 + instant * 0.4 } ?? instant
        }
    }

    /// Where a download is saved.
    enum SaveLocation {
        /// As Settings → Downloads says (ask, or the downloads folder).
        case settings
        /// Straight to the downloads folder, without asking (context menu "Download Image").
        case downloadsFolder
        /// Always asks for a name and place ("Save Image As…").
        case ask
    }

    override init() {
        super.init()
        loadSaved()
    }

    func track(
        _ download: WKDownload, chromeID: Int? = nil, url: URL? = nil, saveLocation: SaveLocation = .settings,
        isPrivate: Bool = false, convertTo: ImageFormat? = nil
    ) {
        let item = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "Download")
        item.saveLocation = saveLocation
        item.convertTo = convertTo
        // Extensions (`chrome.downloads`, its events) never see an Incognito window's downloads:
        // without an id an item is left out of both.
        item.chromeID = isPrivate ? nil : (chromeID ?? reserveChromeID())
        item.url = url ?? download.originalRequest?.url
        item.isPrivate = isPrivate
        attach(download, to: item)
        items.insert(item, at: 0)
        ExtensionDownloads.shared.created(item)
        bumpPulse(isPrivate: isPrivate)
        let state = Self.window(isPrivate: isPrivate)
        if AppSettings.shared.downloads.showPanelOnStart, state.downloadsButtonShowing {
            state.downloadsVisible = true
        }
    }

    /// Files that are safe to open straight away, like Safari's "open safe files" list.
    private static let safeExtensions: Set<String> = [
        "pdf", "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "txt", "rtf", "csv", "md",
        "mp3", "m4a", "wav", "aac", "mp4", "mov", "m4v",
    ]

    private func item(for download: WKDownload) -> DownloadItem? {
        items.first { $0.download === download }
    }

    /// Hands a WebKit download to an item (a new one, or one being retried / resumed) and
    /// follows its progress.
    func attach(_ download: WKDownload, to item: DownloadItem) {
        download.delegate = self
        item.download = download
        item.dataStore = download.webView?.configuration.websiteDataStore ?? item.dataStore
        if let store = item.dataStore, store.isPersistent {
            item.profileID = BrowserState.shared.profiles.first { $0.dataStore === store }?.id ?? item.profileID
        }
        item.state = .running
        item.resumeData = nil
        item.lastSampleTime = nil
        item.bytesPerSecond = nil
        // Observe the byte count rather than the fraction: with no Content-Length the fraction
        // never moves, but bytes still arrive.
        item.observation = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self, weak item] progress, _ in
            let value = progress.fractionCompleted
            let received = progress.completedUnitCount
            let total = progress.totalUnitCount
            DispatchQueue.main.async {
                guard let self, let item else { return }
                item.pendingProgress = (value, received, total)
                let elapsed = Date().timeIntervalSince(item.lastProgressUpdate)
                if elapsed >= 1.0 / 15.0 {
                    self.flushDownloadProgress(item)
                } else if item.progressWork == nil {
                    let work = DispatchWorkItem { [weak self, weak item] in
                        guard let self, let item else { return }
                        self.flushDownloadProgress(item)
                    }
                    item.progressWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 15.0, execute: work)
                }
            }
        }
        startSpeedSampling()
        ExtensionDownloads.shared.changed(item)
    }

    func flushDownloadProgress(_ item: DownloadItem) {
        item.progressWork?.cancel()
        item.progressWork = nil
        guard let pending = item.pendingProgress else { return }
        item.pendingProgress = nil
        item.lastProgressUpdate = Date()
        let totalChanged = item.totalBytes != pending.total
        item.fraction = pending.fraction
        item.bytesReceived = pending.received
        item.totalBytes = pending.total
        if totalChanged { ExtensionDownloads.shared.changed(item) }
    }

    /// Stops a download, keeping what has arrived when the server allows it, so Resume can carry on.
    func cancel(_ item: DownloadItem) {
        flushDownloadProgress(item)
        if item.transfer != nil || item.isQueued || item.startPending {
            pause(item)
            item.state = .failed("Cancelled")
            ExtensionDownloads.shared.changed(item)
            return
        }
        let download = item.download
        item.state = .failed("Cancelled")
        item.download = nil
        item.observation = nil
        ExtensionDownloads.shared.changed(item)
        guard let download else { Self.discardPartialFile(of: item); scheduleSave(); return }
        download.cancel { [weak self, weak item] data in
            DispatchQueue.main.async {
                guard let item else { return }
                item.resumeData = data
                if data == nil { Self.discardPartialFile(of: item) }
                self?.scheduleSave()
            }
        }
    }

    /// Takes finished and failed downloads off the list: one kind of window's downloads, or
    /// (nil) all of them; with `since`, only those started since then. Running, paused and
    /// queued downloads stay, with their part files: they aren't finished, only waiting.
    func clearFinished(isPrivate: Bool? = nil, since: Date? = nil) {
        let gone = items.filter {
            $0.isClearable && (isPrivate == nil || $0.isPrivate == isPrivate) && (since == nil || $0.startedAt >= since!)
        }
        gone.forEach(Self.discardIncompleteFile)
        items.removeAll { item in gone.contains { $0 === item } }
        scheduleSave()
    }

    func reveal(_ item: DownloadItem) {
        guard let url = item.destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// The end of every finished web download, from WebKit or the multi-connection engine (one
    /// place, so the two can't drift apart): Gatekeeper's flag, the size on disk, the Dock bounce,
    /// opening safe files when the user asked, and torrent files to the torrent client.
    func didFinish(_ item: DownloadItem, counted: Int64) {
        if let destination = item.destination { Self.markQuarantined(destination, source: item.url) }
        item.fraction = 1
        item.finishedAt = Date()
        // The file on disk is the truth; fall back to what the progress counted.
        let onDisk = (try? item.destination?.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }
        let size = onDisk.map(Int64.init) ?? counted
        item.bytesReceived = size
        item.totalBytes = size
        item.state = .finished
        scheduleSave()
        ExtensionDownloads.shared.changed(item)
        if let path = item.destination?.path {
            // Makes the Downloads stack in the Dock bounce, like other browsers.
            DistributedNotificationCenter.default().post(
                name: Notification.Name("com.apple.DownloadFileFinished"), object: path
            )
        }
        if AppSettings.shared.downloads.openSafeFiles, let url = item.destination,
           Self.safeExtensions.contains(url.pathExtension.lowercased()) {
            NSWorkspace.shared.open(url)
        }
        fileDidFinish(item)
        releaseIdleHelpers()
    }

    /// Deletes what a download that was replacing a file had written so far.
    static func discardPartialFile(of item: DownloadItem) {
        guard let temp = item.partialFile else { return }
        item.partialFile = nil
        try? FileManager.default.removeItem(at: temp)
    }

    /// Gives a finished download Gatekeeper's "downloaded from the internet" flag, so macOS
    /// checks an app, installer or disk image from it before it first opens, as with Safari.
    /// Tuff isn't sandboxed, so nothing adds the flag for it; one WebKit already set is kept.
    static func markQuarantined(_ file: URL, source: URL?) {
        var url = file
        if let existing = try? url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties,
           !existing.isEmpty { return }
        var properties: [String: Any] = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "Tuff",
        ]
        if let source, ["http", "https"].contains(source.scheme?.lowercased() ?? "") {
            properties[kLSQuarantineDataURLKey as String] = source
        }
        var values = URLResourceValues()
        values.quarantineProperties = properties
        do {
            try url.setResourceValues(values)
        } catch {
            NSLog("Tuff: couldn’t mark \(file.lastPathComponent) as downloaded: \(error.localizedDescription)")
        }
    }

    static func downloadsFolder() -> URL {
        let downloads = AppSettings.shared.downloads.folder
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: downloads.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        return downloads
    }

    static func cleanFilename(_ filename: String) -> String {
        var clean = filename.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        // No name (or only dots and spaces, which would make a hidden or empty one): "Download".
        while clean.first == "." || clean.first?.isWhitespace == true { clean.removeFirst() }
        clean = clean.trimmed
        return clean.isEmpty ? "Download" : clean
    }

    static func uniqueDestination(for filename: String, excluding item: DownloadItem? = nil) -> URL {
        uniqueDestination(at: downloadsFolder().appendingPathComponent(cleanFilename(filename)), excluding: item)
    }

    static func uniqueDestination(at candidate: URL, excluding item: DownloadItem? = nil) -> URL {
        let clean = candidate.lastPathComponent
        let base = (clean as NSString).deletingPathExtension
        let ext = (clean as NSString).pathExtension
        var candidate = candidate
        var n = 2
        // Running, paused, queued and resumable downloads hold their names and part files too.
        var taken = Set<String>()
        var takenParts = Set<String>()
        for other in shared.items where other !== item {
            let active = other.state == .running || other.transferState != nil || other.resumeData != nil || other.partialFile != nil
            guard active else { continue }
            if let path = other.destination?.standardizedFileURL.path {
                taken.insert(path)
                takenParts.insert(path + ".tuffpart")
            }
            if let path = other.transferState?.destination {
                let standard = URL(fileURLWithPath: path).standardizedFileURL.path
                taken.insert(standard)
                takenParts.insert(standard + ".tuffpart")
            }
            if let part = other.transferState?.partPath {
                takenParts.insert(URL(fileURLWithPath: part).standardizedFileURL.path)
            }
        }
        while true {
            let path = candidate.standardizedFileURL.path
            let part = path + ".tuffpart"
            let inUse = FileManager.default.fileExists(atPath: candidate.path)
                || FileManager.default.fileExists(atPath: candidate.path + ".tuffpart")
                || taken.contains(path)
                || takenParts.contains(part)
            if !inUse { break }
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = candidate.deletingLastPathComponent().appendingPathComponent(name)
            n += 1
        }
        return candidate
    }

    /// A `.tuffpart` path for `destination` that doesn't collide with another download's part file
    /// (matters even when explicitly overwriting an existing file).
    static func uniquePartPath(for destination: URL, excluding item: DownloadItem? = nil) -> String {
        var taken = Set<String>()
        for other in shared.items where other !== item {
            if let part = other.transferState?.partPath {
                taken.insert(URL(fileURLWithPath: part).standardizedFileURL.path)
            }
        }
        let standard = destination.standardizedFileURL.path
        let direct = destination.path + ".tuffpart"
        if !taken.contains(standard + ".tuffpart") && !FileManager.default.fileExists(atPath: direct) {
            return direct
        }
        var n = 2
        while true {
            let candidate = "\(destination.path).\(n).tuffpart"
            let candidateStandard = "\(standard).\(n).tuffpart"
            if !taken.contains(candidateStandard) && !FileManager.default.fileExists(atPath: candidate) {
                return candidate
            }
            n += 1
        }
    }

    static func preferredDestination(for item: DownloadItem?, suggested: String) -> URL {
        guard let requested = item?.requestedFilename else { return uniqueDestination(for: suggested, excluding: item) }
        let parts = requested.split(separator: "/").map { cleanFilename(String($0)) }
        let destination = parts.reduce(downloadsFolder()) { $0.appendingPathComponent($1) }
        return item?.conflictAction == .uniquify ? uniqueDestination(at: destination, excluding: item) : destination
    }

    static func shouldAsk(for item: DownloadItem?, destination: URL) -> Bool {
        let asks = switch item?.saveLocation ?? .settings {
        case .settings: AppSettings.shared.downloads.askWhereToSave
        case .downloadsFolder: false
        case .ask: true
        }
        return asks || item?.conflictAction == .prompt && FileManager.default.fileExists(atPath: destination.path)
    }

    @discardableResult
    static func prepareDestination(_ url: URL) -> Bool {
        (try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
    }
}

extension DownloadManager: WKDownloadDelegate {
    func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let item = item(for: download)
        let proceed: () -> Void = {
            let destination = Self.preferredDestination(for: item, suggested: suggestedFilename)
            let accept: (URL) -> Void = { url in
                guard Self.prepareDestination(url) else {
                    item?.state = .failed("Couldn’t create the destination folder")
                    if let item { ExtensionDownloads.shared.changed(item) }
                    completionHandler(nil)
                    return
                }
                item?.filename = url.lastPathComponent
                item?.destination = url
                // Time spent in the save panel isn't download time.
                item?.startedAt = Date()
                if let item { ExtensionDownloads.shared.changed(item) }
                let saveWithWebKit = {
                    // Replacing a file (the save panel asked first): WebKit won't overwrite one, so the
                    // download goes to a temporary name beside it and replaces it only once it has
                    // finished. A download that fails or is cancelled leaves the old file as it was.
                    if FileManager.default.fileExists(atPath: url.path) {
                        let temp = url.deletingLastPathComponent()
                            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).download")
                        item?.partialFile = temp
                        completionHandler(temp)
                    } else {
                        completionHandler(url)
                    }
                }
                // Big files from servers that take ranges go to the multi-connection engine instead,
                // once it has shown it can fetch them; until then WebKit's download waits here.
                if let item, self.takeOver(download, item: item, response: response, destination: url, carryOn: { keep in
                    if keep { saveWithWebKit() } else { completionHandler(nil) }
                }) {
                    return
                }
                saveWithWebKit()
            }
            guard Self.shouldAsk(for: item, destination: destination) else {
                accept(destination)
                return
            }
            Self.prepareDestination(destination)
            let panel = NSSavePanel()
            panel.directoryURL = destination.deletingLastPathComponent()
            panel.nameFieldStringValue = destination.lastPathComponent
            panel.canCreateDirectories = true
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                if response == .OK, let url = panel.url {
                    accept(url)
                } else {
                    item?.state = .failed("Cancelled")
                    item?.download = nil
                    item?.observation = nil
                    if let item { ExtensionDownloads.shared.changed(item) }
                    completionHandler(nil)
                }
            }
            if let window = BrowserState.active.window {
                panel.beginSheetModal(for: window, completionHandler: finish)
            } else {
                finish(panel.runModal())
            }
        }

        if let item, !item.isPrivate, ExtensionEventPush.shared.isListening(to: ["downloads.onDeterminingFilename"]) {
            ExtensionDownloads.shared.determineFilename(
                for: item, suggestedFilename: suggestedFilename, mimeType: response.mimeType
            ) { suggested, conflict in
                if let suggested { item.requestedFilename = suggested }
                if let conflict { item.conflictAction = conflict }
                proceed()
            }
        } else {
            proceed()
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        flushDownloadProgress(item)
        // An image to save in another format: converted off the main thread, then finished.
        if let format = item.convertTo, item.partialFile == nil, let source = item.destination {
            item.convertTo = nil
            DispatchQueue.global(qos: .userInitiated).async {
                let encoded = ImageConversion.encodedFile(source, as: format)
                DispatchQueue.main.async {
                    if let encoded, let destination = item.destination,
                       let converted = ImageConversion.replace(destination, with: encoded, as: format) {
                        item.destination = converted
                        item.filename = converted.lastPathComponent
                    }
                    self.downloadDidFinish(download)
                }
            }
            return
        }
        if let temp = item.partialFile, let destination = item.destination {
            item.partialFile = nil
            do {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                item.state = .failed("Couldn’t replace \(destination.lastPathComponent)")
                item.download = nil
                item.observation = nil
                ExtensionDownloads.shared.changed(item)
                self.scheduleSave()
                return
            }
        }
        item.download = nil
        item.observation = nil
        item.resumeData = nil
        didFinish(item, counted: max(download.progress.completedUnitCount, item.bytesReceived))
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download) else { return }
        flushDownloadProgress(item)
        // With resume data the partial file is what Resume carries on from.
        if resumeData == nil { Self.discardPartialFile(of: item) }
        item.resumeData = resumeData
        item.state = .failed(error.localizedDescription)
        item.download = nil
        item.observation = nil
        scheduleSave()
        ExtensionDownloads.shared.changed(item)
        releaseIdleHelpers()
    }
}
