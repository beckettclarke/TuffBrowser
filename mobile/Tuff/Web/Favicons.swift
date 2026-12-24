import ImageIO
import Observation
import SwiftUI
import WebKit

/// Site icons for suggestions and tab pictures, one per site (host and port), kept small in memory
/// and as PNGs in the caches folder.
///
/// A page that finishes loading says which icon it declares (`learn(from:)`): its touch icon, else
/// its biggest icon, else /favicon.ico. A site asked for that no page has shown this run gets its
/// /favicon.ico, once. Downloads carry no cookies, and go only to the site itself.
@MainActor
@Observable
final class Favicons {
    static let shared = Favicons()
    /// Private tabs' icons, in memory only: the ones on disk say which sites were visited.
    static let incognito = Favicons(folder: nil)

    private var icons: [String: UIImage] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var learnedThisRun: Set<String> = []
    @ObservationIgnored private let folder: URL?

    /// Pixels on the long side of a stored icon.
    private nonisolated static let size: CGFloat = 96
    /// A stored icon older than this is looked for again when one of its site's pages loads.
    private static let refreshAfter: TimeInterval = 7 * 24 * 3600

    init(folder: URL? = Paths.caches.appendingPathComponent("favicons", isDirectory: true)) {
        self.folder = folder
        if let folder { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    func forget() {
        if !icons.isEmpty { icons = [:] }
        asked = []
        learnedThisRun = []
    }

    static func siteKey(for url: URL) -> String? {
        guard url.scheme == "http" || url.scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    /// The site's icon if there is one yet; asking starts looking (disk, then the site), and views
    /// that asked are redrawn when it arrives.
    func icon(for url: URL?) -> UIImage? {
        guard let url else { return nil }
        if let owner = ExtensionManager.shared.record(ofPage: url) { return ExtensionManager.shared.icon(for: owner) }
        guard let key = Self.siteKey(for: url) else { return nil }
        if let icon = icons[key] { return icon }
        if asked.insert(key).inserted {
            let file = file(for: key)
            Task {
                if let file, let image = await Self.readImage(file) {
                    icons[key] = image
                } else if !learnedThisRun.contains(key), let fallback = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL {
                    await download([fallback], key: key)
                }
            }
        }
        return nil
    }

    /// The site's icon if it's in memory; asks for nothing.
    func known(for url: URL) -> UIImage? { Self.siteKey(for: url).flatMap { icons[$0] } }

    /// Takes an icon another device had, for a site that has none here.
    func adopt(_ image: UIImage, for url: URL) {
        guard let key = Self.siteKey(for: url), icons[key] == nil, let file = file(for: key),
              !FileManager.default.fileExists(atPath: file.path) else { return }
        icons[key] = image
        asked.insert(key)
        Task.detached(priority: .utility) { try? image.pngData()?.write(to: file, options: .atomic) }
    }

    /// Finds the icon a page that just loaded declares, and keeps it.
    func learn(from webView: WKWebView) {
        guard let page = webView.url, let key = Self.siteKey(for: page), !learnedThisRun.contains(key) else { return }
        learnedThisRun.insert(key)
        let file = file(for: key)
        if let file, let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           Date().timeIntervalSince(modified) < Self.refreshAfter {
            asked.insert(key)
            if icons[key] == nil { Task { icons[key] = await Self.readImage(file) } }
            return
        }
        webView.evaluateJavaScript(Self.declaredIconsScript) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var candidates = (result as? [String] ?? []).compactMap { URL(string: $0) }
                    .filter { $0.scheme == "https" || $0.scheme == "http" }
                if let fallback = URL(string: "/favicon.ico", relativeTo: page)?.absoluteURL { candidates.append(fallback) }
                Task { await self.download(candidates, key: key) }
            }
        }
    }

    /// The page's icon links, best first: touch icons, then the rest by declared size; SVGs left
    /// out (UIImage can't draw them).
    private static let declaredIconsScript = """
    (function () {
      var links = Array.prototype.slice.call(document.querySelectorAll('link[rel~="icon"], link[rel~="apple-touch-icon"], link[rel~="apple-touch-icon-precomposed"]'));
      function score(l) {
        var rel = (l.rel || '').toLowerCase(), size = 0;
        (l.sizes && l.sizes.value || '').split(/\\s+/).forEach(function (s) { var n = parseInt(s, 10); if (n > size) size = n; });
        return (rel.indexOf('apple-touch-icon') >= 0 ? 1000 : 0) + Math.min(size, 512);
      }
      return links.filter(function (l) { return l.href && !/\\.svg(\\?|$)/i.test(l.href) && (l.type || '').indexOf('svg') < 0; })
        .sort(function (a, b) { return score(b) - score(a); })
        .slice(0, 3).map(function (l) { return l.href; });
    })();
    """

    private func download(_ candidates: [URL], key: String) async {
        for candidate in candidates {
            guard let image = await Self.fetch(candidate) else { continue }
            icons[key] = image
            guard let file = file(for: key) else { return }
            Task.detached(priority: .utility) { try? image.pngData()?.write(to: file, options: .atomic) }
            return
        }
    }

    private func file(for key: String) -> URL? {
        folder?.appendingPathComponent(key.replacingOccurrences(of: ":", with: "_") + ".png")
    }

    /// No cookies either way: the site learns its icon was asked for, not by whom.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        return URLSession(configuration: configuration)
    }()

    private nonisolated static func fetch(_ url: URL) async -> UIImage? {
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 2_000_000 else { return nil }
        return downscaled(data)
    }

    private nonisolated static func readImage(_ file: URL) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return UIImage(data: data, scale: 3)
        }.value
    }

    /// The largest image in the file (an .ico holds several), at most `size` pixels across.
    private nonisolated static func downscaled(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var best = 0, bestWidth = 0
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
            if width > bestWidth { best = index; bestWidth = width }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard bestWidth >= 16, let image = CGImageSourceCreateThumbnailAtIndex(source, best, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image, scale: 3, orientation: .up)
    }
}

/// A site's icon in a rounded square, or a globe until there is one.
struct SiteIcon: View {
    let url: URL?
    var size: CGFloat = 24
    var icons = Favicons.shared

    var body: some View {
        if let image = icons.icon(for: url) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else {
            Image(systemName: "globe")
                .font(.system(size: size * 0.75, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}
