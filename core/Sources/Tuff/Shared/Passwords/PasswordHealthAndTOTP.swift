import CryptoKit
import Foundation

// MARK: - TOTP (RFC 6238)

/// Pure-Swift RFC 6238 TOTP generator supporting raw Base32 secrets and `otpauth://totp/...` URIs.
enum TOTP {
    enum Algorithm: String {
        case sha1 = "SHA1"
        case sha256 = "SHA256"
        case sha512 = "SHA512"
    }

    struct Config: Equatable {
        var secret: Data
        var digits: Int = 6
        var period: Int = 30
        var algorithm: Algorithm = .sha1
    }

    struct Generated: Equatable {
        let code: String
        let secondsRemaining: Int
        let period: Int

        /// Spaced for readability: `123 456`.
        var formatted: String {
            guard code.count == 6 else { return code }
            let mid = code.index(code.startIndex, offsetBy: 3)
            return "\(code[..<mid]) \(code[mid...])"
        }
    }

    /// Parses either an `otpauth://totp/...` URI or a raw Base32 secret string.
    static func parse(_ input: String) -> Config? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("otpauth://") {
            guard let components = URLComponents(string: trimmed),
                  components.host?.lowercased() == "totp",
                  let items = components.queryItems else { return nil }
            let map = Dictionary(items.compactMap { item in item.value.map { (item.name.lowercased(), $0) } }, uniquingKeysWith: { a, _ in a })
            guard let rawSecret = map["secret"], let secret = decodeBase32(rawSecret), !secret.isEmpty else { return nil }
            let digits = Int(map["digits"] ?? "") ?? 6
            let period = Int(map["period"] ?? "") ?? 30
            let algo = Algorithm(rawValue: (map["algorithm"] ?? "SHA1").uppercased()) ?? .sha1
            guard (6...8).contains(digits), period > 0 else { return nil }
            return Config(secret: secret, digits: digits, period: period, algorithm: algo)
        }
        guard let secret = decodeBase32(trimmed), !secret.isEmpty else { return nil }
        return Config(secret: secret)
    }

    static func generate(from rawSecret: String, at date: Date = Date()) -> Generated? {
        guard let config = parse(rawSecret) else { return nil }
        return generate(config: config, at: date)
    }

    static func generate(config: Config, at date: Date = Date()) -> Generated {
        let seconds = Int64(floor(date.timeIntervalSince1970))
        let period = max(1, config.period)
        let counter = UInt64(max(0, seconds) / Int64(period))
        var bigEndian = counter.bigEndian
        let msg = Data(bytes: &bigEndian, count: MemoryLayout<UInt64>.size)
        let key = SymmetricKey(data: config.secret)

        let digestBytes: [UInt8]
        switch config.algorithm {
        case .sha1:
            digestBytes = Array(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: key))
        case .sha256:
            digestBytes = Array(HMAC<SHA256>.authenticationCode(for: msg, using: key))
        case .sha512:
            digestBytes = Array(HMAC<SHA512>.authenticationCode(for: msg, using: key))
        }

        let offset = Int(digestBytes[digestBytes.count - 1] & 0x0f)
        let binary = (UInt32(digestBytes[offset] & 0x7f) << 24)
            | (UInt32(digestBytes[offset + 1]) << 16)
            | (UInt32(digestBytes[offset + 2]) << 8)
            | UInt32(digestBytes[offset + 3])
        var mod: UInt32 = 1
        for _ in 0..<config.digits { mod *= 10 }
        let value = binary % mod
        let code = String(format: "%0\(config.digits)u", value)
        let elapsed = Int(max(0, seconds) % Int64(period))
        return Generated(code: code, secondsRemaining: period - elapsed, period: period)
    }

    static func decodeBase32(_ input: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt8] = [:]
        for (idx, ch) in alphabet.enumerated() { lookup[ch] = UInt8(idx) }
        var cleaned = ""
        for ch in input.uppercased() {
            if ch == " " || ch == "-" || ch == "=" { continue }
            guard lookup[ch] != nil else { return nil }
            cleaned.append(ch)
        }
        guard !cleaned.isEmpty else { return nil }
        var out = Data()
        var buffer: UInt32 = 0
        var bits = 0
        for ch in cleaned {
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | UInt32(val)
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> bits) & 0xff))
            }
        }
        return out
    }
}

// MARK: - Local Password Health

/// Evaluates saved passwords strictly on device for weakness and reuse (no third-party network checks).
enum PasswordHealth {
    enum Issue: Equatable, Hashable {
        case weak(String)
        case reused(Int)
        case insecureHTTP

        var label: String {
            switch self {
            case .weak(let reason): "Weak (\(reason))"
            case .reused(let count): "Reused on \(count) sites"
            case .insecureHTTP: "Unencrypted HTTP"
            }
        }

        var symbol: String {
            switch self {
            case .weak: "exclamationmark.shield.fill"
            case .reused: "doc.on.doc.fill"
            case .insecureHTTP: "lock.open.fill"
            }
        }
    }

    struct Summary: Equatable {
        var issuesByLogin: [UUID: [Issue]]
        var weakCount: Int
        var reusedCount: Int
        var insecureCount: Int

        var totalAtRisk: Int { issuesByLogin.count }
    }

    private static let commonPasswords: Set<String> = [
        "password", "123456", "12345678", "123456789", "1234567890", "qwerty", "qwerty123",
        "abc123", "password1", "password123", "admin", "letmein", "welcome", "monkey",
        "dragon", "baseball", "football", "iloveyou", "trustno1", "sunshine", "master",
        "shadow", "111111", "000000", "654321", "passw0rd", "p@ssw0rd", "changeme", "default",
    ]

    static func weaknessReason(for password: String) -> String? {
        let lower = password.lowercased()
        if commonPasswords.contains(lower) { return "common password" }
        if password.count < 8 { return "too short" }
        let uniqueChars = Set(password).count
        if uniqueChars <= 3 { return "too repetitive" }
        let hasLower = password.contains(where: \.isLowercase)
        let hasUpper = password.contains(where: \.isUppercase)
        let hasDigit = password.contains(where: \.isNumber)
        let hasSymbol = password.contains { !$0.isLetter && !$0.isNumber }
        let classes = [hasLower, hasUpper, hasDigit, hasSymbol].filter { $0 }.count
        if password.count < 10 && classes < 3 { return "easy to guess" }
        if password.count < 12 && classes < 2 { return "only one character type" }
        return nil
    }

    static func analyze(_ logins: [SavedLogin]) -> Summary {
        // Count how many distinct origins use each password.
        var originsByPassword: [String: Set<String>] = [:]
        for login in logins where !login.password.isEmpty {
            originsByPassword[login.password, default: []].insert(login.origin)
        }

        var byLogin: [UUID: [Issue]] = [:]
        var weakCount = 0
        var reusedCount = 0
        var insecureCount = 0

        for login in logins {
            var issues: [Issue] = []
            if let reason = weaknessReason(for: login.password) {
                issues.append(.weak(reason))
                weakCount += 1
            }
            let siteCount = originsByPassword[login.password]?.count ?? 0
            if siteCount >= 2 {
                issues.append(.reused(siteCount))
                reusedCount += 1
            }
            if login.origin.lowercased().hasPrefix("http://") {
                issues.append(.insecureHTTP)
                insecureCount += 1
            }
            if !issues.isEmpty {
                byLogin[login.id] = issues
            }
        }
        return Summary(issuesByLogin: byLogin, weakCount: weakCount, reusedCount: reusedCount, insecureCount: insecureCount)
    }
}
