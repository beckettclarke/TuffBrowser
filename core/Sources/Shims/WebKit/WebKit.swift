import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The names of WebKit's that shared files mention beside code tuff-core uses. Nothing here shows a page: the Windows app
// runs the same scripts in WebView2 itself.

public final class WKFrameInfo {}

public final class WKSecurityOrigin {
    public let `protocol` = "", host = "", port = 0
}

public final class WKContentWorld: @unchecked Sendable {
    public static let page = WKContentWorld(), defaultClient = WKContentWorld()
    public static func world(name: String) -> WKContentWorld { WKContentWorld() }
}

public enum WKUserScriptInjectionTime { case atDocumentStart, atDocumentEnd }

public final class WKUserScript: @unchecked Sendable {
    public let source: String
    public init(source: String, injectionTime: WKUserScriptInjectionTime, forMainFrameOnly: Bool, in world: WKContentWorld) {
        self.source = source
    }
}

public final class WKUserContentController {
    public func addUserScript(_ script: WKUserScript) {}
}

public final class WKHTTPCookieStore {
    public func getAllCookies(_ done: @escaping ([HTTPCookie]) -> Void) { done([]) }
}

public final class WKWebsiteDataStore {
    public let httpCookieStore = WKHTTPCookieStore()
}

public final class WKWebView {
    public struct Unavailable: Error {}
    public func callAsyncJavaScript(
        _ body: String, arguments: [String: Any] = [:], in frame: WKFrameInfo? = nil, in world: WKContentWorld,
        completionHandler: ((Result<Any, Error>) -> Void)? = nil
    ) {
        completionHandler?(.failure(Unavailable()))
    }
}
