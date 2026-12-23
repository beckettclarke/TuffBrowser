import Foundation
import WebKit

/// HTTPS for every site, not only the ones WebKit knows support it (`upgradeKnownHostsToHTTPS`).
///
/// "Upgrade to HTTPS" tries https first and quietly falls back to http when the site has no
/// secure version, as Safari does. "Always use secure connections" doesn't fall back by
/// itself: a site without https gets a warning whose "Continue to Site"
/// lets that site use http until Tuff quits.
///
/// Addresses that can't have a public certificate (localhost, IP addresses, `.local`, names
/// without a dot) are left as typed.
enum HTTPSUpgrade {
    /// Sites let through on http from the warning page, until Tuff quits.
    private static var allowedHTTP: Set<String> = []
    private static var incognitoAllowedHTTP: Set<String> = []

    /// How WebKit should treat a main-frame navigation to `url`. The address may already be the
    /// https one WebKit made of an http address; it gets the same policy, or the fallback to
    /// http wouldn't happen.
    /// `upgrades` and `only` are the user's two settings.
    static func policy(for url: URL, incognito: Bool, upgrades: Bool, only: Bool) -> WKWebpagePreferences.UpgradeToHTTPSPolicy {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(), !isExempt(host),
              !allowsHTTP(host: host, incognito: incognito) else { return .keepAsRequested }
        if only { return .errorOnFailure }
        return upgrades ? .automaticFallbackToHTTP : .keepAsRequested
    }

    /// Names that can't get a certificate from a public authority: a local server, a router,
    /// a printer or an intranet name.
    static func isExempt(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host.contains(":") || !host.contains(".") { return true }
        if host.split(separator: ".").allSatisfy({ Int($0) != nil }) { return true }
        return [".localhost", ".local", ".internal", ".lan", ".home.arpa", ".test"].contains { host.hasSuffix($0) }
    }

    static func allowsHTTP(host: String, incognito: Bool) -> Bool {
        let host = host.lowercased()
        return allowedHTTP.contains(host) || (incognito && incognitoAllowedHTTP.contains(host))
    }

    static func allowHTTP(host: String, incognito: Bool) {
        if incognito {
            incognitoAllowedHTTP.insert(host.lowercased())
        } else {
            allowedHTTP.insert(host.lowercased())
        }
    }

    /// Called when Incognito ends.
    static func forgetIncognito() { incognitoAllowedHTTP.removeAll() }

    /// Failures that say nothing about https: the site can't be reached at all, so the usual
    /// error page fits better than a warning about an insecure connection.
    static func isUnreachable(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
            NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
        ].contains(error.code)
    }
}
