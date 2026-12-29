import Foundation

// Plain Foundation helpers both apps use. Moved here from the desktop app's Utilities.swift.

// MARK: - Strings / URLs

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The string as a JavaScript string literal that is safe inside an HTML `<script>`
    /// element: `<` and `>` are escaped, so no `</script>`, `<!--` or `<script` in the text can
    /// change how the HTML parser reads the script (`<!--` and then `<script` keep it from ever
    /// ending), and U+2028 / U+2029 are escaped for older JavaScript.
    var scriptStringLiteral: String {
        guard let data = try? JSONSerialization.data(withJSONObject: [self]),
              let array = String(data: data, encoding: .utf8),
              array.count >= 2 else {
            return "\"\""
        }
        return String(array.dropFirst().dropLast())
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}

extension URL {
    /// Host without a leading "www.", or the filename for local `file://` URLs.
    var displayHost: String {
        if isFileURL { return lastPathComponent.isEmpty ? path : lastPathComponent }
        guard let host = host(percentEncoded: false), !host.isEmpty else { return absoluteString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// This Mac itself (localhost, 127.x.x.x, ::1), which browsers trust over plain http.
    var isLoopback: Bool {
        guard let host = host(percentEncoded: false)?.lowercased() else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "[::1]"
            || host.hasPrefix("127.") && host.split(separator: ".").count == 4
    }

    /// Two addresses for the same page: ignores the #fragment, a trailing slash, "www." and
    /// http vs https.
    func isSamePage(as other: URL) -> Bool {
        pageKey == other.pageKey
    }

    /// The same comparison for a set of pages, without re-parsing every URL for each lookup.
    var pageKey: String {
        guard var parts = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return absoluteString }
        parts.fragment = nil
        if parts.scheme?.lowercased() == "http" { parts.scheme = "https" }
        if let host = parts.host?.lowercased() { parts.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
        while parts.path.count > 1, parts.path.hasSuffix("/") { parts.path.removeLast() }
        if parts.path == "/" { parts.path = "" }
        return parts.string ?? absoluteString
    }

    /// `scheme://host[:port]` of an http or https address, which passwords and permissions are kept under;
    /// nil for a page that isn't on the web.
    var webOrigin: String? {
        guard let scheme = scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        let port = port.flatMap { $0 != (scheme == "https" ? 443 : 80) ? ":\($0)" : nil } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    /// Splits the host into a dim prefix (subdomains) and the emphasised registrable part.
    var hostParts: (prefix: String, domain: String) {
        let host = displayHost
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count > 2, !labels.allSatisfy({ Int($0) != nil }) else { return ("", host) }
        var keep = 2
        let last = labels[labels.count - 1], second = labels[labels.count - 2]
        if last.count == 2, second.count <= 3, labels.count > 3 || ["co", "com", "org", "net", "ac", "gov"].contains(second) {
            keep = min(3, labels.count)
        }
        if labels.count <= keep { return ("", host) }
        let prefix = labels.dropLast(keep).joined(separator: ".") + "."
        let domain = labels.suffix(keep).joined(separator: ".")
        return (prefix, domain)
    }
}

/// Coalesces bursts of calls into one, on the main queue.
final class Debouncer {
    private var work: DispatchWorkItem?
    private var firstSchedule: Date?
    private let delay: TimeInterval
    private let maximumWait: TimeInterval?
    init(delay: TimeInterval, maximumWait: TimeInterval? = nil) {
        self.delay = delay
        self.maximumWait = maximumWait
    }

    var isWaiting: Bool { work != nil }

    func schedule(_ block: @escaping () -> Void) {
        let now = Date()
        let first = firstSchedule ?? now
        firstSchedule = first
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.work = nil
            self?.firstSchedule = nil
            block()
        }
        work = item
        let wait = maximumWait.map { min(delay, max(0, first.timeIntervalSince(now) + $0)) } ?? delay
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    func cancel() {
        work?.cancel()
        work = nil
        firstSchedule = nil
    }
}

/// Text to look for in a great many others, compared byte for byte.
///
/// `String.contains` goes through Foundation's general search, a few microseconds each time:
/// looking through 20,000 pages of history for what was typed took 70–150 ms a keystroke. Both
/// sides must already be in the same case (and the same Unicode form, as text that has only
/// been lowercased is).
struct ByteNeedle {
    private let bytes: ContiguousArray<UInt8>
    private let isASCII: Bool

    init(_ text: String) {
        let arr = ContiguousArray(text.utf8)
        bytes = arr
        isASCII = arr.allSatisfy { $0 < 0x80 }
    }

    var isEmpty: Bool { bytes.isEmpty }

    @inline(__always)
    private static func asciiLower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? (b &+ 32) : b
    }

    func isIn(_ text: String) -> Bool {
        if bytes.isEmpty { return true }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            guard hay.count >= bytes.count, let base = hay.baseAddress else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                memmem(base, hay.count, needle.baseAddress, needle.count) != nil
            }
        }
        // Text that isn't stored as UTF-8 (bridged from Objective-C): the slow way.
        return found ?? text.contains(String(decoding: bytes, as: UTF8.self))
    }

    func isPrefix(of text: String) -> Bool {
        if bytes.isEmpty { return true }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            guard hay.count >= bytes.count, let base = hay.baseAddress else { return false }
            return bytes.withUnsafeBufferPointer { needle in
                memcmp(base, needle.baseAddress, needle.count) == 0
            }
        }
        return found ?? text.hasPrefix(String(decoding: bytes, as: UTF8.self))
    }

    /// Case-insensitive substring check assuming the needle itself is already lowercased.
    /// Scans UTF-8 bytes directly without allocating a lowercased copy of `text`.
    func isInCaseInsensitive(_ text: String) -> Bool {
        if bytes.isEmpty { return true }
        guard isASCII else { return isIn(text.lowercased()) }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            isInASCIIFolded(hay)
        }
        return found ?? isIn(text.lowercased())
    }

    /// Case-insensitive prefix check assuming the needle itself is already lowercased.
    func isPrefixCaseInsensitive(of text: String) -> Bool {
        if bytes.isEmpty { return true }
        guard isASCII else { return isPrefix(of: text.lowercased()) }
        let found = text.utf8.withContiguousStorageIfAvailable { hay -> Bool in
            isPrefixASCIIFolded(hay)
        }
        return found ?? isPrefix(of: text.lowercased())
    }

    func isInASCIIFolded(_ hay: UnsafeBufferPointer<UInt8>) -> Bool {
        let nCount = bytes.count
        if nCount == 0 { return true }
        guard hay.count >= nCount, let hBase = hay.baseAddress else { return false }
        return bytes.withUnsafeBufferPointer { needle -> Bool in
            guard let nBase = needle.baseAddress else { return false }
            let first = nBase[0]
            let limit = hay.count - nCount
            var i = 0
            while i <= limit {
                if Self.asciiLower(hBase[i]) == first {
                    var j = 1
                    while j < nCount && Self.asciiLower(hBase[i &+ j]) == nBase[j] { j &+= 1 }
                    if j == nCount { return true }
                }
                i &+= 1
            }
            return false
        }
    }

    func isPrefixASCIIFolded(_ hay: UnsafeBufferPointer<UInt8>) -> Bool {
        let nCount = bytes.count
        if nCount == 0 { return true }
        guard hay.count >= nCount, let hBase = hay.baseAddress else { return false }
        return bytes.withUnsafeBufferPointer { needle -> Bool in
            guard let nBase = needle.baseAddress else { return false }
            for i in 0..<nCount {
                if Self.asciiLower(hBase[i]) != nBase[i] { return false }
            }
            return true
        }
    }

    /// Matches `isPrefix` / `isIn` against the display host portion of an HTTP(S) URL string
    /// (after `://` and optional `www.`, before `/`, `:`, `?`, `#`) without allocating.
    func matchDisplayHost(of url: URL) -> (isPrefix: Bool, isIn: Bool) {
        if bytes.isEmpty { return (true, true) }
        guard isASCII, !url.isFileURL else {
            let host = url.displayHost.lowercased()
            let prefix = isPrefix(of: host)
            return (prefix, prefix || isIn(host))
        }
        let raw = url.absoluteString
        let matched = raw.utf8.withContiguousStorageIfAvailable { buf -> (Bool, Bool)? in
            guard let slice = Self.displayHostSlice(in: buf) else { return nil }
            let prefix = isPrefixASCIIFolded(slice)
            return (prefix, prefix || isInASCIIFolded(slice))
        } ?? nil
        if let matched { return matched }
        let host = url.displayHost.lowercased()
        let prefix = isPrefix(of: host)
        return (prefix, prefix || isIn(host))
    }

    /// Exact case-insensitive equality against a lowercased `displayHost`.
    static func matchesDisplayHost(_ lowercasedHost: String, of url: URL) -> Bool {
        guard !url.isFileURL, lowercasedHost.utf8.allSatisfy({ $0 < 0x80 }) else {
            return url.displayHost.lowercased() == lowercasedHost
        }
        let raw = url.absoluteString
        let fast = raw.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            guard let slice = displayHostSlice(in: buf) else { return nil }
            return lowercasedHost.utf8.withContiguousStorageIfAvailable { target -> Bool in
                guard slice.count == target.count,
                      let sBase = slice.baseAddress, let tBase = target.baseAddress else { return false }
                for i in 0..<slice.count {
                    if asciiLower(sBase[i]) != tBase[i] { return false }
                }
                return true
            }
        } ?? nil
        return fast ?? (url.displayHost.lowercased() == lowercasedHost)
    }

    private static func displayHostSlice(in buf: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8>? {
        guard let base = buf.baseAddress else { return nil }
        let count = buf.count
        var i = 0
        while i + 2 < count {
            if base[i] == 0x3A && base[i + 1] == 0x2F && base[i + 2] == 0x2F { // "://"
                var start = i + 3
                var end = start
                while end < count {
                    let c = base[end]
                    if c == 0x2F || c == 0x3A || c == 0x3F || c == 0x23 { break } // / : ? #
                    if c == 0x25 || c == 0x40 || c >= 0x80 { return nil } // percent-encoded, userinfo, or non-ASCII: fall back
                    end += 1
                }
                if end - start > 4,
                   asciiLower(base[start]) == 0x77,
                   asciiLower(base[start + 1]) == 0x77,
                   asciiLower(base[start + 2]) == 0x77,
                   base[start + 3] == 0x2E { // "www."
                    start += 4
                }
                guard end > start else { return nil }
                return UnsafeBufferPointer(start: base + start, count: end - start)
            }
            i += 1
        }
        return nil
    }
}
