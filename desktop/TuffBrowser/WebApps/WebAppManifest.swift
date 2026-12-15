import AppKit

/// The parts of a web app manifest (`<link rel=manifest>`) Tuff uses, read by the spec's rules:
/// addresses resolve against the manifest's own, `start_url` must be on the page's origin, and
/// it must sit inside `scope` (else the defaults are used).
struct WebAppManifest: Equatable {
    struct Icon: Equatable {
        var url: URL
        /// The largest side it says it has; 0 for "any" (an SVG) or unknown.
        var size: Int
        var maskable: Bool
        var monochrome: Bool
        var type: String?
    }

    var name: String?
    var shortName: String?
    var startURL: URL
    var scope: URL
    var display: String?
    var themeColor: String?
    var backgroundColor: String?
    var icons: [Icon]

    static func parse(_ data: Data, manifestURL: URL, documentURL: URL) -> WebAppManifest? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func string(_ key: String) -> String? {
            (json[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        let documentOrigin = WebAppConfig.Origin(documentURL)

        var start = documentURL
        if let raw = string("start_url"), let url = URL(string: raw, relativeTo: manifestURL)?.absoluteURL,
           documentOrigin != nil, WebAppConfig.Origin(url) == documentOrigin {
            start = url
        }
        start = start.withoutFragment

        let defaultScope = Self.directory(of: start)
        var scope = defaultScope
        if let raw = string("scope"), let url = URL(string: raw, relativeTo: manifestURL)?.absoluteURL,
           WebAppConfig.Origin(url) == WebAppConfig.Origin(start) {
            let candidate = url.withoutQueryOrFragment
            if WebAppConfig.scope(candidate.absoluteString, contains: start) { scope = candidate }
        }

        let icons = (json["icons"] as? [[String: Any]] ?? []).compactMap { entry -> Icon? in
            guard let src = (entry["src"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !src.isEmpty,
                  let url = URL(string: src, relativeTo: manifestURL)?.absoluteURL,
                  ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            let purposes = Set(((entry["purpose"] as? String) ?? "any").lowercased().split(separator: " ").map(String.init))
            return Icon(
                url: url,
                size: Self.largestSide(entry["sizes"] as? String),
                maskable: purposes.contains("maskable"),
                monochrome: purposes == ["monochrome"],
                type: (entry["type"] as? String)?.lowercased()
            )
        }

        return WebAppManifest(
            name: string("name"),
            shortName: string("short_name"),
            startURL: start,
            scope: scope,
            display: string("display"),
            themeColor: string("theme_color").flatMap(Self.hexColor),
            backgroundColor: string("background_color").flatMap(Self.hexColor),
            icons: icons
        )
    }

    /// The default scope: the start address with everything after its last "/" taken off.
    static func directory(of url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let path = components.percentEncodedPath
        if let slash = path.lastIndex(of: "/") {
            components.percentEncodedPath = String(path[...slash])
        } else {
            components.percentEncodedPath = "/"
        }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    /// "192x192 512x512" → 512; "any" → 0.
    static func largestSide(_ sizes: String?) -> Int {
        guard let sizes else { return 0 }
        return sizes.lowercased().split(separator: " ").compactMap { size -> Int? in
            let parts = size.split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
            return min(w, h)
        }.max() ?? 0
    }

    /// `#abc`, `#aabbcc`, `#aabbccdd` or `rgb(…)` as `#AABBCC`. Named colours and the rest are
    /// left out: the page's own colour takes over as soon as it has painted.
    static func hexColor(_ css: String) -> String? {
        let s = css.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("#") {
            var hex = String(s.dropFirst())
            guard hex.allSatisfy(\.isHexDigit) else { return nil }
            if hex.count == 3 || hex.count == 4 { hex = hex.prefix(3).map { "\($0)\($0)" }.joined() }
            guard hex.count == 6 || hex.count == 8 else { return nil }
            return "#" + hex.prefix(6).uppercased()
        }
        if s.hasPrefix("rgb"), let color = NSColor(cssRGB: s) { return color.hexString }
        if s == "white" { return "#FFFFFF" }
        if s == "black" { return "#000000" }
        return nil
    }
}

/// What the page says about itself, read from its `<head>` when the user installs it.
struct WebAppPageInfo: Equatable {
    struct Link: Equatable {
        var url: URL
        var size: Int
    }

    var url: URL
    var title: String?
    var manifestURL: URL?
    var appName: String?
    var themeColor: String?
    var touchIcons: [Link] = []
    var icons: [Link] = []

    /// Gathers it from the page (`WebAppInstaller.pageInfo`); runs in Tuff's content world.
    static let script = """
    (function () {
      function abs(href) { try { return new URL(href, document.baseURI).href; } catch (e) { return null; } }
      function side(sizes) {
        var best = 0;
        String(sizes || '').toLowerCase().split(/\\s+/).forEach(function (s) {
          var m = /^(\\d+)x(\\d+)$/.exec(s); if (m) best = Math.max(best, Math.min(+m[1], +m[2]));
        });
        return best;
      }
      function links(test) {
        return Array.prototype.slice.call(document.querySelectorAll('link[rel][href]')).filter(function (l) {
          return test(' ' + l.rel.toLowerCase() + ' ');
        }).map(function (l) { return { url: abs(l.getAttribute('href')), size: side(l.getAttribute('sizes')) }; })
          .filter(function (l) { return l.url; });
      }
      function meta(name) {
        var m = document.querySelector('meta[name="' + name + '"]');
        return m ? (m.getAttribute('content') || '').trim() : '';
      }
      var manifest = document.querySelector('link[rel~="manifest" i][href]');
      return JSON.stringify({
        title: document.title || '',
        manifest: manifest ? abs(manifest.getAttribute('href')) : null,
        appName: meta('application-name') || meta('apple-mobile-web-app-title'),
        themeColor: meta('theme-color'),
        touchIcons: links(function (r) { return r.indexOf(' apple-touch-icon ') >= 0 || r.indexOf(' apple-touch-icon-precomposed ') >= 0; }),
        icons: links(function (r) { return r.indexOf(' icon ') >= 0; })
      });
    })()
    """

    init(url: URL, title: String? = nil, manifestURL: URL? = nil, appName: String? = nil, themeColor: String? = nil,
         touchIcons: [Link] = [], icons: [Link] = []) {
        self.url = url
        self.title = title
        self.manifestURL = manifestURL
        self.appName = appName
        self.themeColor = themeColor
        self.touchIcons = touchIcons
        self.icons = icons
    }

    init?(json: String, url: URL) {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func links(_ key: String) -> [Link] {
            (dict[key] as? [[String: Any]] ?? []).compactMap { entry in
                guard let raw = entry["url"] as? String, let url = URL(string: raw) else { return nil }
                return Link(url: url, size: (entry["size"] as? NSNumber)?.intValue ?? 0)
            }
        }
        self.init(
            url: url,
            title: (dict["title"] as? String)?.trimmed.nilIfEmpty,
            manifestURL: (dict["manifest"] as? String).flatMap(URL.init(string:)),
            appName: (dict["appName"] as? String)?.trimmed.nilIfEmpty,
            themeColor: (dict["themeColor"] as? String).flatMap(WebAppManifest.hexColor),
            touchIcons: links("touchIcons"),
            icons: links("icons")
        )
    }
}

/// What installing the page would make: its name, pages, colour and the icons to try, best first.
struct WebAppPlan: Equatable {
    struct IconSource: Equatable {
        var url: URL
        /// Drawn to the edges of its square (a maskable or Apple touch icon), so it fills the tile.
        var fullBleed: Bool
    }

    var name: String
    var startURL: URL
    var scope: URL
    var themeColor: String?
    var backgroundColor: String?
    var manifestURL: URL?
    var icons: [IconSource]

    /// From the manifest when the page has one; else the page itself, scoped to its whole site.
    static func make(page: WebAppPageInfo, manifest: WebAppManifest?) -> WebAppPlan {
        let host = page.url.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? "Web App"
        let name = manifest?.name ?? manifest?.shortName ?? page.appName ?? Self.shortTitle(page.title) ?? host

        var icons: [IconSource] = []
        if let manifest {
            let usable = manifest.icons.filter { !$0.monochrome && $0.type != "image/svg+xml" && !$0.url.pathExtension.lowercased().hasPrefix("svg") }
            // Maskable icons are made to be cropped to a shape, as a Mac icon is; big ones first.
            icons += usable.filter { $0.maskable && $0.size >= 180 }.sorted { $0.size > $1.size }
                .map { IconSource(url: $0.url, fullBleed: true) }
            icons += usable.filter { !$0.maskable && $0.size >= 180 }.sorted { $0.size > $1.size }
                .map { IconSource(url: $0.url, fullBleed: false) }
        }
        // Apple touch icons are opaque squares, made to be rounded.
        icons += page.touchIcons.sorted { $0.size > $1.size }.map { IconSource(url: $0.url, fullBleed: true) }
        if let manifest {
            icons += manifest.icons.filter { !$0.monochrome && $0.size < 180 && $0.type != "image/svg+xml" }
                .sorted { $0.size > $1.size }.map { IconSource(url: $0.url, fullBleed: $0.maskable) }
        }
        icons += page.icons.filter { !$0.url.pathExtension.lowercased().hasPrefix("svg") }
            .sorted { $0.size > $1.size }.map { IconSource(url: $0.url, fullBleed: false) }
        var seen = Set<URL>()
        icons = icons.filter { seen.insert($0.url).inserted }

        let start = manifest?.startURL ?? page.url.withoutFragment
        let scope = manifest?.scope ?? Self.siteRoot(of: page.url)
        return WebAppPlan(
            name: String(name.prefix(60)),
            startURL: start,
            scope: scope,
            themeColor: manifest?.themeColor ?? page.themeColor,
            backgroundColor: manifest?.backgroundColor,
            manifestURL: manifest.map { _ in page.manifestURL } ?? nil,
            icons: icons
        )
    }

    /// A page with no manifest belongs to the app with every other page on its origin.
    static func siteRoot(of url: URL) -> URL {
        var components = URLComponents()
        components.scheme = url.scheme
        components.host = url.host
        components.port = url.port
        components.path = "/"
        return components.url ?? url
    }

    /// "Inbox (3) - Example Mail" → "Example Mail": a title's last part is usually the site's name.
    static func shortTitle(_ title: String?) -> String? {
        guard let title = title?.trimmed.nilIfEmpty else { return nil }
        for separator in [" | ", " – ", " — ", " - ", " · "] {
            if let last = title.components(separatedBy: separator).last?.trimmed, last.count >= 2, last != title {
                return last
            }
        }
        return title.count <= 40 ? title : nil
    }
}

extension URL {
    var withoutFragment: URL {
        guard fragment != nil, var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.fragment = nil
        return components.url ?? self
    }

    var withoutQueryOrFragment: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.query = nil
        components.fragment = nil
        return components.url ?? self
    }
}
