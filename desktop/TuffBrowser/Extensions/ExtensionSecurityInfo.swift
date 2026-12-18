import CryptoKit
import Foundation
import Security
import WebKit

/// Firefox `browser.webRequest.getSecurityInfo(requestId, options)`: caches TLS `SecTrust`
/// objects observed during HTTPS handshakes (`Tab+Web`'s `didReceive challenge`) and extracts
/// Firefox-shaped `SecurityInfo` + `CertificateInfo` dictionaries on demand.
final class ExtensionSecurityInfo {
    static let shared = ExtensionSecurityInfo()

    struct TrustSnapshot {
        let trust: SecTrust
        let isException: Bool
        let recordedAt: Date
    }

    private var cache: [String: TrustSnapshot] = [:]
    private var order: [String] = []
    private let maxEntries = 256
    /// Reading a trust's chain evaluates it first if nothing has yet (the trust WebKit hands a
    /// challenge was evaluated in the network process, not here), which can wait on OCSP / CRL
    /// requests. So it never happens on the main thread.
    private static let queue = DispatchQueue(label: "ExtensionSecurityInfo", qos: .userInitiated)

    private static func cacheKey(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port > 0 ? port : 443)"
    }

    /// Whether the system rejects `trust`, evaluating it if that hasn't happened yet. Blocks.
    private static func isUntrusted(_ trust: SecTrust) -> Bool {
        var result: SecTrustResultType = .invalid
        if SecTrustGetTrustResult(trust, &result) == errSecSuccess, result != .invalid {
            return result == .deny || result == .fatalTrustFailure || result == .recoverableTrustFailure
        }
        return !SecTrustEvaluateWithError(trust, nil)
    }

    /// Records the server trust observed for `(host, port)`. Called from `Tab+Web` on
    /// `NSURLAuthenticationMethodServerTrust` challenges.
    func record(trust: SecTrust, host: String, port: Int, isException: Bool) {
        let key = Self.cacheKey(host: host, port: port)
        let snapshot = TrustSnapshot(trust: trust, isException: isException, recordedAt: Date())
        if cache[key] == nil {
            order.append(key)
            if order.count > maxEntries {
                cache.removeValue(forKey: order.removeFirst())
            }
        }
        cache[key] = snapshot
    }

    /// Builds a Firefox `webRequest.SecurityInfo` dictionary for `url` (and optional `tab`).
    /// Call on the main thread; `completion` runs there, after the certificates are read on
    /// a queue of their own.
    func securityInfo(for url: URL?, tab: Tab?, options: [String: Any],
                      completion: @escaping ([String: Any]) -> Void) {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "wss" else {
            return completion([
                "state": "insecure",
                "isUntrusted": false,
                "certificates": [[String: Any]](),
            ])
        }

        let host = url.host(percentEncoded: false)?.lowercased() ?? ""
        let port = url.port ?? 443
        let includeChain = options["certificateChain"] as? Bool ?? false
        let includeRawDER = options["rawDER"] as? Bool ?? false

        let snapshot = cache[Self.cacheKey(host: host, port: port)]
        let trust: SecTrust?
        if let tabTrust = tab?.webView?.serverTrust,
           tab?.url?.host(percentEncoded: false)?.lowercased() == host,
           (tab?.url?.port ?? 443) == port {
            trust = tabTrust
        } else {
            trust = snapshot?.trust
        }

        guard let trust else {
            return completion([
                "state": "secure",
                "isUntrusted": false,
                "protocolVersion": "unknown",
                "certificates": [[String: Any]](),
            ])
        }

        // A certificate the user let through is untrusted by definition.
        let isException = snapshot?.isException ?? false
        Self.queue.async {
            let info = Self.securityInfo(
                from: trust,
                isUntrustedOverride: isException ? true : nil,
                isException: isException,
                includeChain: includeChain,
                includeRawDER: includeRawDER
            )
            DispatchQueue.main.async { completion(info) }
        }
    }

    /// Extracts a Firefox `SecurityInfo` dictionary directly from a `SecTrust`. This can
    /// evaluate the trust, which blocks: never call it on the main thread.
    static func securityInfo(
        from trust: SecTrust,
        isUntrustedOverride: Bool? = nil,
        isException: Bool = false,
        includeChain: Bool = false,
        includeRawDER: Bool = false
    ) -> [String: Any] {
        let untrusted = isUntrustedOverride ?? Self.isUntrusted(trust)

        let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        let selected = includeChain ? chain : Array(chain.prefix(1))
        let certificates = selected.enumerated().map { idx, cert in
            certificateInfo(
                from: cert,
                isBuiltInRoot: idx == chain.count - 1 && chain.count > 1 && isSelfSigned(cert),
                includeRawDER: includeRawDER
            )
        }

        let state: String = (untrusted && !isException) ? "broken" : "secure"
        var info: [String: Any] = [
            "state": state,
            "isUntrusted": untrusted,
            "protocolVersion": "TLSv1.3",
            "certificates": certificates,
        ]
        if let leaf = certificates.first, let validity = leaf["validity"] as? [String: Any],
           let end = validity["end"] as? Int64, end < Int64(Date().timeIntervalSince1970 * 1000) {
            info["isNotValidAtThisTime"] = true
        }
        return info
    }

    /// Extracts a Firefox `webRequest.CertificateInfo` dictionary from a `SecCertificate`.
    static func certificateInfo(
        from certificate: SecCertificate,
        isBuiltInRoot: Bool = false,
        includeRawDER: Bool = false
    ) -> [String: Any] {
        let der = SecCertificateCopyData(certificate) as Data
        let sha256Hex = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        let sha1Hex = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")

        let summary = (SecCertificateCopySubjectSummary(certificate) as String?) ?? ""
        let values = SecCertificateCopyValues(certificate, [
            kSecOIDX509V1SubjectName,
            kSecOIDX509V1IssuerName,
            kSecOIDX509V1ValidityNotBefore,
            kSecOIDX509V1ValidityNotAfter,
        ] as CFArray, nil) as? [CFString: Any]

        let subject = Self.formatDistinguishedName(values?[kSecOIDX509V1SubjectName]) ?? (summary.isEmpty ? "" : "CN=\(summary)")
        let issuer = Self.formatDistinguishedName(values?[kSecOIDX509V1IssuerName]) ?? ""

        let notBefore = Self.validityMillis(values?[kSecOIDX509V1ValidityNotBefore]) ?? 0
        let notAfter = Self.validityMillis(values?[kSecOIDX509V1ValidityNotAfter]) ?? 0

        let serialData = SecCertificateCopySerialNumberData(certificate, nil) as Data?
        let serialHex = serialData?.map { String(format: "%02X", $0) }.joined(separator: ":") ?? ""

        let spkiBase64: String
        if let key = SecCertificateCopyKey(certificate),
           let keyData = SecKeyCopyExternalRepresentation(key, nil) as Data? {
            spkiBase64 = Data(SHA256.hash(data: keyData)).base64EncodedString()
        } else {
            spkiBase64 = Data(SHA256.hash(data: der)).base64EncodedString()
        }

        var dict: [String: Any] = [
            "subject": subject,
            "issuer": issuer,
            "validity": ["start": notBefore, "end": notAfter],
            "fingerprint": ["sha1": sha1Hex, "sha256": sha256Hex],
            "serialNumber": serialHex,
            "isBuiltInRoot": isBuiltInRoot,
            "subjectPublicKeyInfoDigest": ["sha256": spkiBase64],
        ]
        if includeRawDER {
            dict["rawDER"] = der.map { Int($0) }
        }
        return dict
    }

    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? else { return false }
        return subject == issuer
    }

    private static func validityMillis(_ entry: Any?) -> Int64? {
        guard let dict = entry as? [CFString: Any], let raw = dict[kSecPropertyKeyValue] else { return nil }
        if let date = raw as? Date {
            return Int64((date.timeIntervalSince1970 * 1000).rounded())
        }
        if let seconds = raw as? NSNumber {
            // Security.framework stores validity timestamps as CFAbsoluteTime (seconds since 2001-01-01).
            let date = Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
            return Int64((date.timeIntervalSince1970 * 1000).rounded())
        }
        return nil
    }

    private static func formatDistinguishedName(_ entry: Any?) -> String? {
        guard let dict = entry as? [CFString: Any],
              let items = dict[kSecPropertyKeyValue] as? [[CFString: Any]] else { return nil }
        let labels: [String: String] = [
            String(kSecOIDCommonName): "CN",
            String(kSecOIDOrganizationName): "O",
            String(kSecOIDOrganizationalUnitName): "OU",
            String(kSecOIDCountryName): "C",
            String(kSecOIDStateProvinceName): "ST",
            String(kSecOIDLocalityName): "L",
        ]
        var parts: [String] = []
        for item in items {
            guard let label = item[kSecPropertyKeyLabel] as? String,
                  let value = item[kSecPropertyKeyValue] else { continue }
            let key = labels[label] ?? label
            parts.append("\(key)=\(value)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ",")
    }
}
