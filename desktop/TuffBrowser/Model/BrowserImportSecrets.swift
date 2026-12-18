import Foundation

// Passwords, cookies, addresses and cards from other browsers, and the files browsers export
// (Safari's "Export Browsing Data" ZIP, password CSVs, history JSON). The decryption itself is in
// `ImportCrypto.swift`; this reads the browsers' databases and files.

/// A saved sign-in read from another browser or a CSV export.
struct ImportedLogin {
    /// The site, as the browser kept it (`https://example.com/login`, or a bare host from a CSV).
    var address: String
    var username: String
    var password: String
    /// A one-time code secret (Safari's and 1Password's exports carry them).
    var totp: String? = nil
}

/// Addresses and payment cards read from another browser. Their `profile` is filled in when
/// they are added.
struct ImportedAutofill {
    var addresses: [SavedAddress] = []
    var cards: [SavedCard] = []
    var isEmpty: Bool { addresses.isEmpty && cards.isEmpty }
}

extension BrowserImporter {
    // MARK: Chromium

    /// The Chromium browser's key, asking macOS (and so the user) for it. Nil when the browser
    /// never made one: then nothing it stored is encrypted.
    static func chromiumKey(_ source: BrowserSource) throws -> ChromiumKey? {
        do {
            return try ChromiumKey.fromKeychain(services: source.keychainServices, nameHint: source.shortName)
        } catch ChromiumKey.Failure.noKey {
            return nil
        } catch {
            throw ImportProblem.keychainDenied
        }
    }

    /// Sign-ins from Login Data (on this Mac) and Login Data For Account (kept for the Google account).
    static func chromiumLogins(_ profile: URL, key: ChromiumKey?) throws -> [ImportedLogin] {
        var logins: [ImportedLogin] = []
        var seen = Set<String>()
        var found = false
        var undecryptable = 0
        for name in ["Login Data", "Login Data For Account"] {
            let file = profile.appending(path: name)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            found = true
            let db = try SQLiteCopy(file)
            guard db.hasTable("logins") else { continue }
            let never = db.columns("logins").contains("blacklisted_by_user") ? "blacklisted_by_user" : "0"
            try db.query("SELECT origin_url, signon_realm, username_value, password_value, \(never) FROM logins") { row in
                guard row.int(4) == 0 else { return }
                let address = row.text(0).isEmpty ? row.text(1) : row.text(0)
                guard address.hasPrefix("http://") || address.hasPrefix("https://") else { return }
                let blob = row.blob(3)
                let password: String?
                if let key {
                    password = key.decrypt(blob).flatMap { String(data: $0, encoding: .utf8) }
                } else {
                    password = blob.starts(with: Data("v10".utf8)) ? nil : String(data: blob, encoding: .utf8)
                }
                guard let password else { undecryptable += 1; return }
                guard !password.isEmpty else { return }
                let username = row.text(2)
                guard seen.insert(address + "\n" + username + "\n" + password).inserted else { return }
                logins.append(ImportedLogin(address: address, username: username, password: password))
            }
        }
        if !found { throw ImportProblem.missing }
        if logins.isEmpty, undecryptable > 0 { throw ImportProblem.unreadable("Tuff couldn’t unlock them with the key macOS gave.") }
        return logins
    }

    static func chromiumCookies(_ profile: URL, key: ChromiumKey?) throws -> [ImportedCookie] {
        let fm = FileManager.default
        guard let file = ["Cookies", "Network/Cookies"].map({ profile.appending(path: $0) }).first(where: { fm.fileExists(atPath: $0.path) }) else {
            throw ImportProblem.missing
        }
        let db = try SQLiteCopy(file)
        guard db.hasTable("cookies") else { return [] }
        var version = 0
        try? db.query("SELECT value FROM meta WHERE key = 'version'") { version = Int($0.text(0)) ?? 0 }
        let sameSite = db.columns("cookies").contains("samesite") ? "samesite" : "-1"
        let now = Date()
        var cookies: [ImportedCookie] = []
        try db.query("SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure, is_httponly, \(sameSite) FROM cookies") { row in
            let host = row.text(0)
            var value = row.text(2)
            let encrypted = row.blob(3)
            if value.isEmpty, !encrypted.isEmpty {
                guard let key, var plain = key.decrypt(encrypted) else { return }
                // Since version 24 the value is preceded by the SHA-256 of its host.
                if version >= 24, plain.count >= 32 { plain = plain.dropFirst(32) }
                guard let text = String(data: plain, encoding: .utf8) else { return }
                value = text
            }
            let expires = chromiumDate(row.int(5))
            if let expires, expires <= now { return }
            cookies.append(ImportedCookie(
                name: row.text(1), value: value, domain: host, path: row.text(4),
                expires: expires, isSecure: row.int(6) != 0, isHTTPOnly: row.int(7) != 0,
                sameSite: row.int(8) == 1 ? .sameSiteLax : row.int(8) == 2 ? .sameSiteStrict : nil
            ))
        }
        return cookies
    }

    /// Chromium counts microseconds from 1601; 0 means none.
    static func chromiumDate(_ value: Int) -> Date? {
        value > 0 ? Date(timeIntervalSince1970: Double(value) / 1_000_000 - 11_644_473_600) : nil
    }

    /// Addresses and cards from Web Data. Over the years Chromium kept addresses in three
    /// layouts; whichever this profile has is read.
    static func chromiumAutofill(_ profile: URL, key: ChromiumKey?) throws -> ImportedAutofill {
        let file = profile.appending(path: "Web Data")
        guard FileManager.default.fileExists(atPath: file.path) else { throw ImportProblem.missing }
        let db = try SQLiteCopy(file)
        var result = ImportedAutofill()
        let placeholder = UUID()

        // Cards (the ones kept on this Mac; Google Pay's hold only the last digits).
        let cardColumns = db.columns("credit_cards")
        if cardColumns.contains("card_number_encrypted") {
            let nickname = cardColumns.contains("nickname") ? "IFNULL(nickname, '')" : "''"
            try db.query("SELECT IFNULL(name_on_card, ''), expiration_month, expiration_year, card_number_encrypted, \(nickname) FROM credit_cards") { row in
                let blob = row.blob(3)
                let number: String? = key.flatMap { $0.decrypt(blob) }.flatMap { String(data: $0, encoding: .utf8) }
                    ?? (blob.starts(with: Data("v10".utf8)) ? nil : String(data: blob, encoding: .utf8))
                guard let number, CardNumber.isValid(number), (1...12).contains(row.int(1)), row.int(2) > 0 else { return }
                result.cards.append(SavedCard(profile: placeholder, number: CardNumber.digits(number), name: row.text(0),
                                              expMonth: row.int(1), expYear: row.int(2), nickname: row.text(4)))
            }
        }

        // Addresses: one row of typed values per field.
        for (tokens, owner) in [("address_type_tokens", "addresses"), ("local_addresses_type_tokens", "local_addresses")] where db.hasTable(tokens) {
            var fields: [String: [Int: String]] = [:]
            var order: [String] = []
            let ownerOrder = db.hasTable(owner) && db.columns(owner).contains("use_date") ? owner : nil
            if let ownerOrder {
                try? db.query("SELECT guid FROM \(ownerOrder) ORDER BY use_date DESC") { order.append($0.text(0)) }
            }
            try db.query("SELECT guid, type, value FROM \(tokens)") { row in
                let value = row.text(2).trimmed
                guard !value.isEmpty else { return }
                let guid = row.text(0)
                if fields[guid] == nil, !order.contains(guid) { order.append(guid) }
                fields[guid, default: [:]][row.int(1)] = value
            }
            for guid in order {
                guard let values = fields[guid] else { continue }
                result.addresses.append(chromiumAddress(values, profile: placeholder))
            }
            return result.droppingEmptyAddresses()
        }
        if db.hasTable("autofill_profiles") {
            var names: [String: String] = [:], emails: [String: String] = [:], phones: [String: String] = [:]
            if db.hasTable("autofill_profile_names") {
                try? db.query("SELECT guid, IFNULL(full_name, ''), IFNULL(first_name, ''), IFNULL(middle_name, ''), IFNULL(last_name, '') FROM autofill_profile_names") { row in
                    let full = row.text(1).trimmed
                    names[row.text(0)] = full.isEmpty ? [row.text(2), row.text(3), row.text(4)].map(\.trimmed).filter { !$0.isEmpty }.joined(separator: " ") : full
                }
            }
            if db.hasTable("autofill_profile_emails") { try? db.query("SELECT guid, email FROM autofill_profile_emails") { emails[$0.text(0)] = $0.text(1) } }
            if db.hasTable("autofill_profile_phones") { try? db.query("SELECT guid, number FROM autofill_profile_phones") { phones[$0.text(0)] = $0.text(1) } }
            try db.query("SELECT guid, IFNULL(company_name, ''), IFNULL(street_address, ''), IFNULL(city, ''), IFNULL(state, ''), IFNULL(zipcode, ''), IFNULL(country_code, '') FROM autofill_profiles") { row in
                let guid = row.text(0)
                let lines = splitStreet(row.text(2))
                result.addresses.append(SavedAddress(
                    profile: placeholder, name: names[guid] ?? "", organization: row.text(1), line1: lines.0, line2: lines.1,
                    city: row.text(3), state: row.text(4), postalCode: row.text(5), country: countryName(row.text(6)),
                    phone: phones[guid] ?? "", email: emails[guid] ?? ""
                ))
            }
        }
        return result.droppingEmptyAddresses()
    }

    /// One address from Chromium's typed fields (its `FieldType` numbers).
    static func chromiumAddress(_ v: [Int: String], profile: UUID) -> SavedAddress {
        let name = v[7] ?? [v[3], v[4], v[5]].compactMap { $0 }.joined(separator: " ")
        var line1 = v[30] ?? "", line2 = v[31] ?? ""
        if line1.isEmpty, let street = v[77] { (line1, line2) = splitStreet(street) }
        return SavedAddress(
            profile: profile, name: name, organization: v[60] ?? "", line1: line1, line2: line2,
            city: v[33] ?? "", state: v[34] ?? "", postalCode: v[35] ?? "", country: countryName(v[36] ?? ""),
            phone: v[14] ?? "", email: v[9] ?? ""
        )
    }

    /// A multi-line street address as Tuff's two lines.
    static func splitStreet(_ street: String) -> (String, String) {
        let lines = street.components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
        return (lines.first ?? "", lines.dropFirst().joined(separator: ", "))
    }

    /// "CA" → "Canada"; a name stays as it is.
    static func countryName(_ code: String) -> String {
        let code = code.trimmed
        guard code.count == 2 else { return code }
        return Locale.current.localizedString(forRegionCode: code.uppercased()) ?? code
    }

    // MARK: Firefox

    /// Sign-ins from logins.json, decrypted with key4.db. Throws `.locked` when the profile has a
    /// Primary Password and `primaryPassword` isn't it.
    static func firefoxLogins(_ profile: URL, primaryPassword: String?) throws -> [ImportedLogin] {
        let file = profile.appending(path: "logins.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ImportProblem.unreadable("logins.json isn’t in a format Tuff knows.")
        }
        let entries = (json["logins"] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
        guard !entries.isEmpty else { return [] }
        let store: NSSKeyStore
        do {
            store = try NSSKeyStore(profile: profile, primaryPassword: primaryPassword ?? "")
        } catch NSSKeyStore.Failure.locked {
            throw ImportProblem.locked
        } catch NSSKeyStore.Failure.unreadable(let why) {
            throw ImportProblem.unreadable(why)
        }
        var logins: [ImportedLogin] = []
        var failed = 0
        for entry in entries {
            guard let host = entry["hostname"] as? String, host.hasPrefix("http://") || host.hasPrefix("https://") else { continue }
            guard let user = (entry["encryptedUsername"] as? String).flatMap(store.decrypt(base64:)),
                  let password = (entry["encryptedPassword"] as? String).flatMap(store.decrypt(base64:)) else {
                failed += 1
                continue
            }
            guard !password.isEmpty else { continue }
            logins.append(ImportedLogin(address: host, username: user, password: password))
        }
        if logins.isEmpty, failed > 0 { throw ImportProblem.unreadable("Tuff couldn’t decrypt them.") }
        return logins
    }

    /// Addresses from autofill-profiles.json. (Firefox locks its cards with a key of its own in
    /// the Keychain that only it can use, so they stay behind.)
    static func firefoxAutofill(_ profile: URL) throws -> ImportedAutofill {
        let file = profile.appending(path: "autofill-profiles.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return ImportedAutofill() }
        guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
            throw ImportProblem.unreadable("autofill-profiles.json isn’t in a format Tuff knows.")
        }
        var result = ImportedAutofill()
        for item in (json["addresses"] as? [Any])?.compactMap({ $0 as? [String: Any] }) ?? [] {
            if item["deleted"] as? Bool == true { continue }
            func s(_ key: String) -> String { (item[key] as? String)?.trimmed ?? "" }
            let name = s("name").isEmpty ? [s("given-name"), s("additional-name"), s("family-name")].filter { !$0.isEmpty }.joined(separator: " ") : s("name")
            let lines = splitStreet(s("street-address"))
            result.addresses.append(SavedAddress(
                profile: UUID(), name: name, organization: s("organization"), line1: lines.0, line2: lines.1,
                city: s("address-level2"), state: s("address-level1"), postalCode: s("postal-code"),
                country: countryName(s("country")), phone: s("tel"), email: s("email")
            ))
        }
        return result.droppingEmptyAddresses()
    }

    // MARK: Safari cookies

    /// Safari's Cookies.binarycookies (Full Disk Access, as the rest of Safari's data).
    static func safariCookies() throws -> [ImportedCookie] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let places = [
            "Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies",
            "Library/Cookies/Cookies.binarycookies",
        ].map { home.appending(path: $0) }
        var lastError: Error = ImportProblem.missing
        for file in places {
            do {
                return parseBinaryCookies(try Data(contentsOf: file))
            } catch {
                // Keep the more telling problem (no access over missing).
                if case .noAccess = ImportProblem(error) { lastError = error } else if case .missing = ImportProblem(lastError) { lastError = error }
            }
        }
        throw lastError
    }

    /// Apple's binary cookie format: "cook", page sizes (big-endian), then pages of cookies
    /// (little-endian) with their strings at offsets from each cookie's start.
    static func parseBinaryCookies(_ data: Data, now: Date = Date()) -> [ImportedCookie] {
        let b = [UInt8](data)
        guard b.count >= 8, b[0...3] == [0x63, 0x6F, 0x6F, 0x6B] else { return [] }
        func be32(_ o: Int) -> Int? { o + 4 <= b.count ? Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) : nil }
        func le32(_ o: Int) -> Int? { o + 4 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 : nil }
        func le64double(_ o: Int) -> Double? {
            guard o + 8 <= b.count else { return nil }
            var bits: UInt64 = 0
            for i in 0..<8 { bits |= UInt64(b[o + i]) << (8 * UInt64(i)) }
            return Double(bitPattern: bits)
        }
        func string(_ o: Int, end: Int) -> String {
            guard o >= 0, o < end else { return "" }
            var e = o
            while e < end, b[e] != 0 { e += 1 }
            return String(decoding: b[o..<e], as: UTF8.self)
        }
        guard let pages = be32(4), pages > 0, pages < 100_000 else { return [] }
        var sizes: [Int] = []
        for i in 0..<pages {
            guard let size = be32(8 + 4 * i) else { return [] }
            sizes.append(size)
        }
        var cookies: [ImportedCookie] = []
        var page = 8 + 4 * pages
        for size in sizes {
            defer { page += size }
            let end = page + size
            guard size >= 8, end <= b.count, let count = le32(page + 4), count < 100_000 else { continue }
            for i in 0..<count {
                guard let offset = le32(page + 8 + 4 * i) else { break }
                let c = page + offset
                guard let length = le32(c), length >= 56, c + length <= end,
                      let flags = le32(c + 8), let domainAt = le32(c + 16), let nameAt = le32(c + 20),
                      let pathAt = le32(c + 24), let valueAt = le32(c + 28),
                      let expiry = le64double(c + 40) else { continue }
                let cookieEnd = c + length
                let name = string(c + nameAt, end: cookieEnd)
                let domain = string(c + domainAt, end: cookieEnd)
                guard !name.isEmpty, !domain.isEmpty else { continue }
                let expires = expiry > 0 ? Date(timeIntervalSinceReferenceDate: expiry) : nil
                if let expires, expires <= now { continue }
                cookies.append(ImportedCookie(
                    name: name, value: string(c + valueAt, end: cookieEnd), domain: domain, path: string(c + pathAt, end: cookieEnd),
                    expires: expires, isSecure: flags & 1 != 0, isHTTPOnly: flags & 4 != 0, sameSite: nil
                ))
            }
        }
        return cookies
    }

    // MARK: Exported files

    /// Reads a file another browser exported: Safari's "Export Browsing Data" ZIP (or the folder
    /// it unzips to), a passwords CSV, a bookmarks HTML file, or a history / cards JSON file.
    /// Slow for big exports; call off the main thread.
    static func readExport(_ url: URL) throws -> ImportBundle {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ImportProblem.missing }
        if isFolder.boolValue { return try readExportFolder(url) }
        if url.pathExtension.lowercased() == "zip" {
            let data = try Data(contentsOf: url)
            do { try Zip.validateArchive(data) } catch { throw ImportProblem.unreadable("“\(url.lastPathComponent)” isn’t an export Tuff can open.") }
            let folder = fm.temporaryDirectory.appending(path: "TuffImport-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: folder) }
            do { try Zip.extract(url, to: folder) } catch { throw ImportProblem.unreadable("Couldn’t unzip “\(url.lastPathComponent)”.") }
            return try readExportFolder(folder)
        }
        var bundle = ImportBundle()
        try readExportFile(url, into: &bundle)
        return bundle
    }

    private static func readExportFolder(_ folder: URL) throws -> ImportBundle {
        var bundle = ImportBundle()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw ImportProblem.unreadable("Couldn’t look inside “\(folder.lastPathComponent)”.")
        }
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, values.isSymbolicLink != true,
                  (values.fileSize ?? 0) < 300 << 20 else { continue }
            try? readExportFile(file, into: &bundle)
        }
        return bundle
    }

    /// Adds one exported file's contents to `bundle`, going by its extension and, for JSON, the
    /// `data_type` in its metadata (the format Safari writes and Chrome reads).
    private static func readExportFile(_ file: URL, into bundle: inout ImportBundle) throws {
        switch file.pathExtension.lowercased() {
        case "csv":
            let text = try String(contentsOf: file, encoding: .utf8)
            let logins = PasswordStore.parseCSV(text)
            if !logins.isEmpty { bundle.logins = (bundle.logins ?? []) + logins }
        case "html", "htm":
            guard let parsed = BookmarksHTML.parse(try Data(contentsOf: file)), parsed.pageCount > 0 else { return }
            var imported = bundle.bookmarks ?? ImportedBookmarks()
            let converted = importedBookmarks(parsed)
            imported.bar += converted.bar
            imported.roots += converted.roots
            bundle.bookmarks = imported
        case "json":
            guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
                  let type = (json["metadata"] as? [String: Any])?["data_type"] as? String else { return }
            let items = (json[type] as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
            switch type {
            case "history", "history_visits":
                bundle.history = mergeHistory((bundle.history ?? []) + exportedHistory(items))
            case "payment_cards":
                var autofill = bundle.autofill ?? ImportedAutofill()
                autofill.cards += exportedCards(items)
                bundle.autofill = autofill
            default:
                break
            }
        case "txt":
            let cookies = parseNetscapeCookies(try String(contentsOf: file, encoding: .utf8))
            if !cookies.isEmpty { bundle.cookies = (bundle.cookies ?? []) + cookies }
        default:
            break
        }
    }

    /// Safari's history (one entry per page, `time_usec`) or the portable format (one per visit).
    static func exportedHistory(_ items: [[String: Any]]) -> [HistoryEntry] {
        items.compactMap { item in
            guard let url = (item["url"] as? String).flatMap(URL.init(string:)),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let micros = ((item["time_usec"] ?? item["visit_time_unix_epoch_usec"]) as? NSNumber)?.doubleValue, micros > 0 else { return nil }
            let visits = (item["visit_count"] as? NSNumber)?.intValue ?? 1
            return HistoryEntry(url: url, title: item["title"] as? String ?? "", lastVisit: Date(timeIntervalSince1970: micros / 1_000_000), visits: max(1, visits))
        }
    }

    /// One entry per page: the latest visit's time and title, and the most visits counted.
    static func mergeHistory(_ entries: [HistoryEntry]) -> [HistoryEntry] {
        var byURL: [String: HistoryEntry] = [:]
        var perVisit: [String: Int] = [:]
        for entry in entries {
            let key = entry.url.absoluteString
            perVisit[key, default: 0] += 1
            guard var existing = byURL[key] else { byURL[key] = entry; continue }
            if entry.lastVisit > existing.lastVisit {
                existing.lastVisit = entry.lastVisit
                if !entry.title.isEmpty { existing.title = entry.title }
            }
            existing.visits = max(existing.visits, entry.visits)
            byURL[key] = existing
        }
        let merged = byURL.map { key, entry -> HistoryEntry in
            var entry = entry
            entry.visits = max(entry.visits, perVisit[key] ?? 1)
            return entry
        }
        return Array(merged.sorted { $0.lastVisit > $1.lastVisit }.prefix(historyLimit))
    }

    static func exportedCards(_ items: [[String: Any]]) -> [SavedCard] {
        items.compactMap { item in
            guard let number = item["card_number"] as? String, CardNumber.isValid(number),
                  let month = (item["card_expiration_month"] as? NSNumber)?.intValue, (1...12).contains(month),
                  let year = (item["card_expiration_year"] as? NSNumber)?.intValue, year > 0 else { return nil }
            return SavedCard(profile: UUID(), number: CardNumber.digits(number), name: item["cardholder_name"] as? String ?? "",
                             expMonth: month, expYear: year < 100 ? 2000 + year : year, nickname: item["card_name"] as? String ?? "")
        }
    }

    /// A bookmarks HTML file as an import: its bar's pages for Tuff's bar, its other folders as
    /// folders, and loose pages in "Other Bookmarks".
    static func importedBookmarks(_ parsed: BookmarksHTML.Parsed) -> ImportedBookmarks {
        func convert(_ item: Bookmark) -> ImportedBookmark {
            ImportedBookmark(title: item.title, url: item.url, children: item.children.map(convert))
        }
        var result = ImportedBookmarks()
        var loose: [ImportedBookmark] = []
        for item in parsed.items {
            if item.id == parsed.barID {
                result.bar += item.children.map(convert)
            } else if item.isFolder {
                let folder = convert(item)
                if folder.count > 0 { result.roots.append(folder) }
            } else if item.url != nil {
                loose.append(convert(item))
            }
        }
        if !loose.isEmpty { result.roots.append(ImportedBookmark(title: "Other Bookmarks", url: nil, children: loose)) }
        return result
    }
}

extension ImportedAutofill {
    func droppingEmptyAddresses() -> ImportedAutofill {
        var copy = self
        copy.addresses.removeAll { $0.isEmpty }
        return copy
    }
}
