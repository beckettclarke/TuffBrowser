import Foundation
import WebKit

/// What a download made outside WebKit has to send for the server to take it for the page's own, and what sort of file
/// it brings.
enum DownloadRequest {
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

    /// The cookies a request to `url` would carry, from that website data.
    static func cookieHeader(for url: URL, store: WKWebsiteDataStore, done: @escaping (String?) -> Void) {
        store.httpCookieStore.getAllCookies { cookies in
            let matching = Self.cookies(cookies, for: url)
            done(HTTPCookie.requestHeaderFields(with: matching)["Cookie"])
        }
    }

    /// The Referer for a request to `target` made from `source`, under the default
    /// `strict-origin-when-cross-origin` policy: the full address (no fragment or user info) on the same
    /// origin, only the origin across origins, and nothing from HTTPS to HTTP. Applying it to a Referer
    /// that was already cut down leaves it as it is, so a redirect can't make it longer.
    static func referrer(from source: URL?, to target: URL) -> String? {
        guard let source, var parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme), parts.host != nil
        else { return nil }
        if scheme == "https", target.scheme?.lowercased() != "https" { return nil }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        let sameOrigin = scheme == target.scheme?.lowercased()
            && parts.host?.lowercased() == target.host?.lowercased()
            && (parts.port ?? Self.defaultPort(scheme)) == (target.port ?? Self.defaultPort(target.scheme?.lowercased() ?? ""))
        if !sameOrigin {
            parts.path = "/"
            parts.query = nil
        } else if parts.path.isEmpty {
            parts.path = "/"
        }
        return parts.string
    }

    private static func defaultPort(_ scheme: String) -> Int? {
        scheme == "https" ? 443 : scheme == "http" ? 80 : nil
    }

    /// What sort of file it is, for filters and icons.
    static func category(ofExtension ext: String) -> String {
        switch ext.lowercased() {
        case "mp4", "mkv", "mov", "avi", "webm", "m4v", "wmv", "flv", "ts": return "video"
        case "mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "aiff": return "audio"
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "tiff", "bmp", "avif", "raw": return "image"
        case "zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "tar", "zst": return "archive"
        case "dmg", "pkg", "app", "iso", "exe", "msi", "apk", "ipa": return "app"
        case "pdf", "doc", "docx", "txt", "rtf", "md", "pages", "xls", "xlsx", "csv", "ppt", "pptx", "key", "numbers", "epub": return "document"
        case "torrent": return "torrent"
        default: return "other"
        }
    }
}
