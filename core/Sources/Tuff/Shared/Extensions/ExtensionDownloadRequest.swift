import Foundation

/// What `downloads.download` may ask for, checked as Chrome does.
enum ExtensionDownloadRequest {
    /// Headers Chrome refuses in `downloads.download` (the browser sets them itself). Like
    /// `fetch`, anything starting `Proxy-` or `Sec-` is refused too.
    private static let forbiddenHeaders: Set<String> = [
        "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
        "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive",
        "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade", "user-agent", "via",
    ]

    /// The request `downloads.download` asks for: `method` (GET or POST), `headers` and `body`,
    /// checked the way Chrome checks them, so nothing asked for is silently dropped.
    static func request(url: URL, options: [String: Any]) throws -> URLRequest {
        func failure(_ message: String) -> Error {
            NSError(domain: "Tuff.Downloads", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        guard ["http", "https", "data", "blob"].contains(url.scheme?.lowercased() ?? "") else {
            throw failure("Invalid URL.")
        }
        var request = URLRequest(url: url)
        let method = (options["method"] as? String ?? "GET").uppercased()
        guard method == "GET" || method == "POST" else { throw failure("method must be GET or POST.") }
        request.httpMethod = method
        if let headers = options["headers"] {
            guard let list = headers as? [[String: Any]] else { throw failure("headers must be a list of {name, value}.") }
            for header in list {
                guard let name = header["name"] as? String, !name.isEmpty,
                      name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }) else {
                    throw failure("Invalid header name.")
                }
                let lower = name.lowercased()
                guard !forbiddenHeaders.contains(lower), !lower.hasPrefix("proxy-"), !lower.hasPrefix("sec-") else {
                    throw failure("Unsafe request header: \(name)")
                }
                let value = header["value"] as? String ?? ""
                // By scalar: "\r\n" is one Character, so a Character search misses its "\r".
                guard !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                    throw failure("Invalid value for header \(name).")
                }
                request.addValue(value, forHTTPHeaderField: name)
            }
        }
        if let body = options["body"] {
            guard let text = body as? String else { throw failure("body must be a string.") }
            guard method == "POST" else { throw failure("A body can only be sent with POST.") }
            request.httpBody = Data(text.utf8)
        }
        return request
    }

    static func isValidFilename(_ filename: String) -> Bool {
        let trimmed = filename.trimmed
        guard !trimmed.isEmpty, trimmed == filename, !filename.hasPrefix("/"), !filename.contains("\0") else { return false }
        let parts = filename.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
