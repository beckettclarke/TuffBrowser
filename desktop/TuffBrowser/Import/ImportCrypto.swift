#if canImport(CommonCrypto)
import CommonCrypto
#else
import TuffCommonCrypto
#endif
import CryptoKit
import Foundation
import Security

// Decrypting what other browsers encrypt on this Mac, so an import can bring passwords, cookies
// and cards over without the user exporting anything.
//
// - Chromium browsers (Chrome, Edge, Brave, Arc, Vivaldi, Opera…) encrypt with AES-128-CBC under a
//   key derived from a random password they keep in the login Keychain ("Chrome Safe Storage").
//   Reading that item makes macOS ask the user (their login password, then Allow): once per import.
// - Firefox and its forks (Zen, Waterfox, LibreWolf, Floorp) keep an NSS key database, key4.db,
//   whose key is locked by the Primary Password (empty unless the user set one). logins.json holds
//   each username and password encrypted under it (3DES, or AES-256 since Firefox 144).
// - Safari's passwords are in iCloud Keychain, which no other app can read: its own export
//   (File › Export Browsing Data) is the way in, handled in `BrowserImporter.readSafariExport`.

enum ImportCrypto {
    /// CBC decryption with CommonCrypto; nil when the data or key is wrong. `padded`: strip PKCS#7
    /// padding, which must be valid (CommonCrypto doesn't check it, so a wrong key would otherwise
    /// come back as a block of noise).
    static func decryptCBC(_ data: Data, key: Data, iv: Data, algorithm: CCAlgorithm = CCAlgorithm(kCCAlgorithmAES), padded: Bool = true) -> Data? {
        let block = algorithm == CCAlgorithm(kCCAlgorithm3DES) ? kCCBlockSize3DES : kCCBlockSizeAES128
        guard !data.isEmpty, data.count % block == 0, iv.count == block else { return nil }
        var out = Data(count: data.count + block)
        var written = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), algorithm, CCOptions(0),
                                k.baseAddress, key.count, v.baseAddress, d.baseAddress, data.count,
                                o.baseAddress, outCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        let plain = out.prefix(written)
        guard padded else { return plain }
        guard let last = plain.last, last > 0, Int(last) <= block, plain.suffix(Int(last)).allSatisfy({ $0 == last }) else { return nil }
        return plain.dropLast(Int(last))
    }

    /// CBC encryption, for tests that build the files other browsers write.
    static func encryptCBC(_ data: Data, key: Data, iv: Data, algorithm: CCAlgorithm = CCAlgorithm(kCCAlgorithmAES)) -> Data? {
        let block = algorithm == CCAlgorithm(kCCAlgorithm3DES) ? kCCBlockSize3DES : kCCBlockSizeAES128
        var out = Data(count: data.count + block)
        var written = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCEncrypt), algorithm, CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, d.baseAddress, data.count,
                                o.baseAddress, outCount, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(written)
    }

    static func pbkdf2(_ password: Data, salt: Data, iterations: Int, length: Int, prf: CCPseudoRandomAlgorithm) -> Data? {
        guard iterations > 0, length > 0 else { return nil }
        var derived = Data(count: length)
        let status = derived.withUnsafeMutableBytes { out in
            password.withUnsafeBytes { p in
                salt.withUnsafeBytes { s in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         p.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                         s.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         prf, UInt32(iterations),
                                         out.baseAddress?.assumingMemoryBound(to: UInt8.self), length)
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    /// Removes PKCS#7 padding when it is there.
    static func unpad(_ data: Data, block: Int) -> Data {
        guard let last = data.last, last > 0, Int(last) <= block, data.count >= Int(last),
              data.suffix(Int(last)).allSatisfy({ $0 == last }) else { return data }
        return data.dropLast(Int(last))
    }
}

// MARK: - Chromium

// Windows' browsers keep their keys another way (core/Sources/Tuff/Host/ImportHost.swift).
#if canImport(Darwin)
/// A Chromium browser's encryption key, from its "Safe Storage" Keychain password.
struct ChromiumKey {
    let key: Data

    init(password: Data) {
        key = ImportCrypto.pbkdf2(password, salt: Data("saltysalt".utf8), iterations: 1003, length: 16,
                                  prf: CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)) ?? Data()
    }

    static let iv = Data(repeating: 0x20, count: 16)
    /// Said when nothing could be decrypted.
    static let wrongKey = "Tuff couldn’t unlock them with the key macOS gave."

    static func isEncrypted(_ blob: Data) -> Bool { blob.starts(with: Data("v10".utf8)) }

    static func of(_ source: BrowserSource) throws -> ChromiumKey {
        try fromKeychain(services: source.keychainServices, nameHint: source.shortName)
    }

    /// A value from Login Data, Cookies or Web Data. Values from before Chromium encrypted them
    /// have no "v10" tag and are returned as they are.
    func decrypt(_ blob: Data) -> Data? {
        guard blob.count > 3 else { return blob.isEmpty ? Data() : nil }
        let tag = blob.prefix(3)
        guard tag == Data("v10".utf8) || tag == Data("v11".utf8) else { return blob }
        return ImportCrypto.decryptCBC(Data(blob.dropFirst(3)), key: key, iv: Self.iv)
    }

    /// What Chromium stores, for tests.
    func encrypt(_ plain: Data) -> Data? {
        ImportCrypto.encryptCBC(plain, key: key, iv: Self.iv).map { Data("v10".utf8) + $0 }
    }

    enum Failure: Error {
        /// The browser never stored a key: it has nothing encrypted.
        case noKey
        /// The user didn't let Tuff read it (Deny, or Cancel at the password).
        case denied
    }

    /// Reads the browser's Keychain password, which makes macOS ask the user. Call off the main
    /// thread: it waits for their answer.
    static func fromKeychain(services: [String], nameHint: String) throws -> ChromiumKey {
        var candidates = services
        // A browser we have the wrong name for: look through the items' names (reading names
        // doesn't ask) for one like "<Browser> Safe Storage".
        let word = nameHint.split(separator: " ").first.map { $0.lowercased() } ?? nameHint.lowercased()
        for service in storageServices() where !candidates.contains(service) && service.lowercased().hasPrefix(word) {
            candidates.append(service)
        }
        for service in candidates {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                if let data = result as? Data, !data.isEmpty { return ChromiumKey(password: data) }
            case errSecItemNotFound:
                continue
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
                throw Failure.denied
            default:
                NSLog("Tuff: Keychain read for \(service) failed: \(status)")
                throw Failure.denied
            }
        }
        throw Failure.noKey
    }

    /// Names of the login Keychain's "… Safe Storage" items.
    private static func storageServices() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrService as String] as? String }.filter { $0.hasSuffix("Safe Storage") }
    }
}
#endif

// MARK: - DER

/// Just enough ASN.1 DER for NSS's key database and logins.
indirect enum DER: Equatable {
    case sequence([DER])
    case octets(Data)
    case oid(String)
    case integer(Data)
    case other(UInt8, Data)

    var children: [DER] { if case .sequence(let c) = self { c } else { [] } }
    var data: Data? { if case .octets(let d) = self { d } else { nil } }
    var oidString: String? { if case .oid(let s) = self { s } else { nil } }
    var int: Int? {
        guard case .integer(let d) = self, d.count <= 8 else { return nil }
        return d.reduce(0) { $0 << 8 | Int($1) }
    }
    subscript(_ i: Int) -> DER? { children.indices.contains(i) ? children[i] : nil }

    static func parse(_ data: Data) -> DER? {
        let bytes = [UInt8](data)
        var index = 0
        return read(bytes, &index)
    }

    private static func read(_ b: [UInt8], _ i: inout Int) -> DER? {
        guard i + 2 <= b.count else { return nil }
        let tag = b[i]
        var length = Int(b[i + 1])
        i += 2
        if length & 0x80 != 0 {
            let n = length & 0x7F
            guard n > 0, n <= 4, i + n <= b.count else { return nil }
            length = b[i..<i + n].reduce(0) { $0 << 8 | Int($1) }
            i += n
        }
        guard length >= 0, i + length <= b.count else { return nil }
        let body = Array(b[i..<i + length])
        i += length
        switch tag {
        case 0x30:
            var items: [DER] = []
            var j = 0
            while j < body.count {
                guard let item = read(body, &j) else { return nil }
                items.append(item)
            }
            return .sequence(items)
        case 0x04: return .octets(Data(body))
        case 0x02: return .integer(Data(body))
        case 0x06: return .oid(oid(body))
        default: return .other(tag, Data(body))
        }
    }

    private static func oid(_ b: [UInt8]) -> String {
        guard let first = b.first else { return "" }
        var parts = [Int(first) / 40, Int(first) % 40]
        var value = 0
        for byte in b.dropFirst() {
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 == 0 { parts.append(value); value = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    /// Encodes, for tests that build NSS files.
    var encoded: Data {
        func wrap(_ tag: UInt8, _ body: Data) -> Data {
            var out = Data([tag])
            if body.count < 0x80 {
                out.append(UInt8(body.count))
            } else {
                var n = body.count
                var lengthBytes: [UInt8] = []
                while n > 0 { lengthBytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
                out.append(0x80 | UInt8(lengthBytes.count))
                out.append(contentsOf: lengthBytes)
            }
            return out + body
        }
        switch self {
        case .sequence(let items): return wrap(0x30, items.reduce(Data()) { $0 + $1.encoded })
        case .octets(let d): return wrap(0x04, d)
        case .integer(let d): return wrap(0x02, d)
        case .other(let tag, let d): return wrap(tag, d)
        case .oid(let s):
            let parts = s.split(separator: ".").compactMap { Int($0) }
            guard parts.count >= 2 else { return wrap(0x06, Data()) }
            var body = [UInt8(parts[0] * 40 + parts[1])]
            for var part in parts.dropFirst(2) {
                var chunk = [UInt8(part & 0x7F)]
                part >>= 7
                while part > 0 { chunk.insert(UInt8(part & 0x7F) | 0x80, at: 0); part >>= 7 }
                body += chunk
            }
            return wrap(0x06, Data(body))
        }
    }
}

// MARK: - Firefox (NSS)

/// The keys in a Firefox profile's key4.db, unlocked with its Primary Password.
struct NSSKeyStore {
    enum Failure: Error {
        /// The Primary Password is set and wasn't given (or was wrong).
        case locked
        case unreadable(String)
    }

    static let pbes2 = "1.2.840.113549.1.5.13"
    static let pbkdf2 = "1.2.840.113549.1.5.12"
    static let hmacSHA1 = "1.2.840.113549.2.7"
    static let hmacSHA256 = "1.2.840.113549.2.9"
    static let aes256CBC = "2.16.840.1.101.3.4.1.42"
    static let tripleDESCBC = "1.2.840.113549.3.7"
    static let sha1TripleDES = "1.2.840.113549.1.12.5.1.3"

    /// Each key's ID (the first field of every encrypted login) to its bytes.
    let keys: [Data: Data]

    init(keys: [Data: Data]) { self.keys = keys }

    /// Opens `key4.db` in a profile folder. Throws `.locked` when a Primary Password guards it and
    /// `primaryPassword` isn't it.
    init(profile: URL, primaryPassword: String = "") throws {
        let db = try SQLiteCopy(profile.appending(path: "key4.db"))
        var salt = Data(), check = Data()
        try db.query("SELECT item1, item2 FROM metaData WHERE id = 'password'") { row in
            salt = row.blob(0)
            check = row.blob(1)
        }
        guard !salt.isEmpty, let checkDER = DER.parse(check) else { throw Failure.unreadable("key4.db has no password entry.") }
        let password = Data(primaryPassword.utf8)
        guard let clear = Self.decryptPBE(checkDER, globalSalt: salt, password: password),
              clear.starts(with: Data("password-check".utf8)) else { throw Failure.locked }
        var found: [Data: Data] = [:]
        try db.query("SELECT a11, a102 FROM nssPrivate") { row in
            let blob = row.blob(0), id = row.blob(1)
            guard !id.isEmpty, let der = DER.parse(blob), let key = Self.decryptPBE(der, globalSalt: salt, password: password) else { return }
            found[id] = key
        }
        guard !found.isEmpty else { throw Failure.unreadable("key4.db has no key.") }
        keys = found
    }

    /// Decrypts one of key4.db's password-based entries (`password-check`, a key).
    static func decryptPBE(_ der: DER, globalSalt: Data, password: Data) -> Data? {
        guard let algorithm = der[0], let oid = algorithm[0]?.oidString, let cipher = der[1]?.data else { return nil }
        let hashed = Data(Insecure.SHA1.hash(data: globalSalt + password))
        switch oid {
        case pbes2:
            guard let kdf = algorithm[1]?[0], kdf[0]?.oidString == pbkdf2, let params = kdf[1],
                  let salt = params[0]?.data, let iterations = params[1]?.int,
                  let scheme = algorithm[1]?[1], scheme[0]?.oidString == aes256CBC, let ivBody = scheme[1]?.data else { return nil }
            let length = params[2]?.int ?? 32
            let prfOID = params.children.last?[0]?.oidString
            let prf = prfOID == hmacSHA1 ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
            guard let key = ImportCrypto.pbkdf2(hashed, salt: salt, iterations: iterations, length: length, prf: prf) else { return nil }
            // NSS stores 14 bytes of IV; the IV used is them as a DER octet string.
            let iv = ivBody.count == 14 ? Data([0x04, 0x0E]) + ivBody : ivBody
            guard let plain = ImportCrypto.decryptCBC(cipher, key: key, iv: iv, padded: false) else { return nil }
            return ImportCrypto.unpad(plain, block: 16)
        case sha1TripleDES:
            guard let salt = algorithm[1]?[0]?.data else { return nil }
            let (key, iv) = tripleDESKey(hashedPassword: hashed, entrySalt: salt)
            guard let plain = ImportCrypto.decryptCBC(cipher, key: key, iv: iv, algorithm: CCAlgorithm(kCCAlgorithm3DES), padded: false) else { return nil }
            return ImportCrypto.unpad(plain, block: 8)
        default:
            return nil
        }
    }

    /// NSS's old PBE with SHA-1 and 3DES (key databases from before Firefox 75).
    static func tripleDESKey(hashedPassword hp: Data, entrySalt: Data) -> (key: Data, iv: Data) {
        let pes = entrySalt + Data(repeating: 0, count: max(0, 20 - entrySalt.count))
        let chp = SymmetricKey(data: Data(Insecure.SHA1.hash(data: hp + entrySalt)))
        func hmac(_ d: Data) -> Data { Data(HMAC<Insecure.SHA1>.authenticationCode(for: d, using: chp)) }
        let k1 = hmac(pes + entrySalt)
        let tk = hmac(pes)
        let k2 = hmac(tk + entrySalt)
        let k = k1 + k2
        return (k.prefix(24), k.suffix(8))
    }

    /// Decrypts a logins.json field (base64 DER: key ID, cipher and IV, ciphertext).
    func decrypt(base64 text: String) -> String? {
        guard let blob = Data(base64Encoded: text), let der = DER.parse(blob),
              let id = der[0]?.data, let cipherInfo = der[1], let cipher = der[2]?.data,
              let oid = cipherInfo[0]?.oidString, let iv = cipherInfo[1]?.data else { return nil }
        guard let key = keys[id] ?? (keys.count == 1 ? keys.values.first : nil) else { return nil }
        let plain: Data?
        switch oid {
        case Self.tripleDESCBC:
            guard key.count >= 24 else { return nil }
            plain = ImportCrypto.decryptCBC(cipher, key: key.prefix(24), iv: iv, algorithm: CCAlgorithm(kCCAlgorithm3DES))
        case Self.aes256CBC:
            guard key.count >= 32 else { return nil }
            plain = ImportCrypto.decryptCBC(cipher, key: key.prefix(32), iv: iv)
        default:
            plain = nil
        }
        return plain.flatMap { String(data: $0, encoding: .utf8) }
    }
}
