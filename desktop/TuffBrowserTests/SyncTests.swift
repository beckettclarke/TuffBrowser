import CryptoKit
import XCTest
@testable import Tuff

/// Firefox Sync: the cryptography (checked against published vectors where there are some) and
/// the bookmark merge.
final class SyncTests: XCTestCase {
    func testStorageAddressAndClockAreValidatedBeforeRetrying() throws {
        let endpoint = try XCTUnwrap(SyncStorage.storageEndpoint("https://sync.example:8443/1.5/user"))
        XCTAssertEqual(endpoint.appending(path: "storage/tabs", directoryHint: .notDirectory).absoluteString,
                       "https://sync.example:8443/1.5/user/storage/tabs")
        for address in ["https://[", "/sync", "https:///missing-host", "http://sync.example/",
                        "https://sync.example:65536/", "https://sync.example/path?old=1"] {
            XCTAssertNil(SyncStorage.storageEndpoint(address), address)
        }
        XCTAssertEqual(SyncStorage.serverTime("1780000000.82"), 1_780_000_000)
        for header in ["nan", "inf", "-1", "1e250", "bad date"] {
            XCTAssertNil(SyncStorage.serverTime(header), header)
        }
    }

    @MainActor
    func testTabsSyncCombinesNormalWindowsWithinOneProfile() {
        let windows = [BrowserState.makeWindow(from: .shared), BrowserState.makeWindow(from: .shared), BrowserState.makeIncognito()]
        defer { windows.forEach { $0.tearDownAll() } }
        let profile = UUID()
        for (i, state) in windows.enumerated() {
            state.profiles = [Profile(id: profile, name: "Sync", icon: "star")]
            state.currentSpace.profileID = profile
            let tab = Tab(url: URL(string: "https://example.org/\(i)"))
            tab.lastActive = Date(timeIntervalSince1970: Double(i))
            state.currentSpace.tabs = [tab, Tab(url: URL(string: "tuff://history"))]
        }
        let other = windows[1].addSpace(select: false)
        other.profileID = UUID()
        other.tabs = [Tab(url: URL(string: "https://other.example.org/"))]
        let records = SyncManager.records(of: SyncHost.openTabs(in: windows, profile: profile))
        XCTAssertEqual(records.compactMap { ($0["urlHistory"] as? [String])?.first }, ["https://example.org/1", "https://example.org/0"])
    }

    func testDeletedSyncProfileRequiresExplicitReplacement() throws {
        let old = UUID(), remaining = UUID()
        var state = SyncState()
        state.profileID = old
        let restored = try JSONDecoder().decode(SyncState.self, from: JSONEncoder().encode(state))
        XCTAssertThrowsError(try restored.syncProfile(available: [remaining], needsChoice: false))
        XCTAssertThrowsError(try restored.syncProfile(available: [], needsChoice: false))
        XCTAssertEqual(try restored.syncProfile(available: [remaining, old], needsChoice: false), old)
        XCTAssertEqual(try SyncState().syncProfile(available: [remaining], needsChoice: false), remaining)
    }

    // MARK: Passwords

    /// The first password sync's pairing, indexed, gives exactly what the scan it replaced gave:
    /// on generated logins and records with duplicates, logins of other profiles, records already
    /// synced, ones paired before and ones that aren't for a web page.
    func testLoginPairingMatchesTheOldScan() {
        func origin(_ hostname: Any?) -> String? {
            (hostname as? String).flatMap { SitePermissions.origin(of: URL(string: $0)) }
        }
        func oldPairing(_ mine: [SavedLogin], known: [UUID: String], remote: [String: [String: Any]], base: [String: [String: Any]]) -> ([UUID: String], [String: UUID]) {
            var ids = known.filter { id, _ in mine.contains { $0.id == id } }
            var local: [String: SavedLogin] = [:]
            for login in mine { if let guid = ids[login.id] { local[guid] = login } }
            for login in mine where ids[login.id] == nil {
                let match = remote.first { guid, record in
                    local[guid] == nil && base[guid] == nil && record["password"] is String
                        && origin(record["hostname"]) == login.origin && (record["username"] as? String ?? "") == login.username
                }?.key
                let guid = match ?? "{\(login.id.uuidString.lowercased())}"
                ids[login.id] = guid
                local[guid] = login
            }
            return (ids, local.mapValues(\.id))
        }

        var generator = SystemRandomNumberGenerator()
        for round in 0..<20 {
            let hosts = ["https://a.example", "https://www.b.example", "http://c.example:8080", "https://d.example"]
            let users = ["", "ann", "bob"]
            var mine: [SavedLogin] = []
            for i in 0..<60 {
                let host = hosts[Int.random(in: 0..<hosts.count, using: &generator)]
                let origin = SitePermissions.origin(of: URL(string: host))!
                let user = users[Int.random(in: 0..<users.count, using: &generator)]
                mine.append(SavedLogin(origin: origin, username: user, password: "p\(i)"))
            }
            var remote: [String: [String: Any]] = [:]
            var base: [String: [String: Any]] = [:]
            for i in 0..<80 {
                let guid = "{r\(round)-\(i)}"
                let host = i % 13 == 0 ? "chrome://FirefoxAccounts" : hosts[Int.random(in: 0..<hosts.count, using: &generator)] + (i % 3 == 0 ? "/login" : "")
                var record: [String: Any] = ["id": guid, "hostname": host, "password": "x"]
                if i % 4 != 0 { record["username"] = users[Int.random(in: 0..<users.count, using: &generator)] }
                remote[guid] = record
                if i % 7 == 0 { base[guid] = record }
            }
            var known: [UUID: String] = [:]
            for login in mine.prefix(8) { known[login.id] = "{r\(round)-\(Int.random(in: 0..<80, using: &generator))}" }
            known[UUID()] = "{gone}"

            let expected = oldPairing(mine, known: known, remote: remote, base: base)
            let paired = SyncManager.pairLogins(mine, known: known, remote: remote, base: base)
            XCTAssertEqual(paired.ids, expected.0, "round \(round)")
            XCTAssertEqual(paired.local.mapValues(\.id), expected.1, "round \(round)")
        }
    }

    // MARK: Crypto

    /// The example in Hawk's specification.
    func testHawkHeaderMatchesSpecExample() {
        let header = Hawk.header(
            id: "dh37fgj492je", key: "werxhqb98rpaxn39848xrunpaw3489ruxnpa98w4rxn", method: "GET",
            url: URL(string: "http://example.com:8000/resource/1?b=1&a=2")!, timestamp: 1353832234, nonce: "j4h3g2",
            ext: "some-app-ext-data"
        )
        XCTAssertTrue(header.contains("mac=\"6R4rV5iE+NPoym+WwjeHzjAGXUtLNIxmo1vpMofpLAE=\""), header)
        XCTAssertTrue(header.hasPrefix("Hawk id=\"dh37fgj492je\", ts=\"1353832234\", nonce=\"j4h3g2\""))
    }

    /// RFC 7518 appendix C: the Concat KDF for ECDH-ES.
    func testConcatKDFMatchesRFC7518() {
        let z = Data([158, 86, 217, 29, 129, 113, 53, 211, 114, 131, 66, 131, 191, 132, 38, 156,
                      251, 49, 110, 163, 218, 128, 106, 72, 246, 218, 167, 121, 140, 254, 144, 196])
        let key = JWE.concatKDF(z: z, algorithm: "A128GCM", apu: Data("Alice".utf8), apv: Data("Bob".utf8), bits: 128)
        XCTAssertEqual(key.base64URL, "VqqN6vgjbSBcIijNcacQGg")
    }

    /// A JWE made the way Mozilla's servers make `keys_jwe`, opened with the sign-in's key.
    func testScopedKeysJWEOpens() throws {
        let request = ScopedKeysRequest()
        let jwk = try XCTUnwrap(Data(base64URL: request.jwkParameter).flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: String] })
        let x = try XCTUnwrap(jwk["x"].flatMap { Data(base64URL: $0) }), y = try XCTUnwrap(jwk["y"].flatMap { Data(base64URL: $0) })
        let recipient = try P256.KeyAgreement.PublicKey(x963Representation: Data([0x04]) + x + y)

        let sender = P256.KeyAgreement.PrivateKey()
        let raw = sender.publicKey.x963Representation
        let header: [String: Any] = [
            "alg": "ECDH-ES", "enc": "A256GCM",
            "epk": ["kty": "EC", "crv": "P-256", "x": raw.dropFirst().prefix(32).base64URL, "y": raw.suffix(32).base64URL],
        ]
        let protected = try JSONSerialization.data(withJSONObject: header).base64URL
        let z = try sender.sharedSecretFromKeyAgreement(with: recipient).withUnsafeBytes { Data($0) }
        let cek = JWE.concatKDF(z: z, algorithm: "A256GCM", apu: Data(), apv: Data(), bits: 256)
        let plaintext = Data(#"{"https://identity.mozilla.com/apps/oldsync":{"k":"abc","kid":"1-x"}}"#.utf8)
        let box = try AES.GCM.seal(plaintext, using: SymmetricKey(data: cek), authenticating: Data(protected.utf8))
        let compact = [protected, "", Data(box.nonce).base64URL, box.ciphertext.base64URL, box.tag.base64URL].joined(separator: ".")

        XCTAssertEqual(try request.decrypt(compact), plaintext)
        XCTAssertThrowsError(try ScopedKeysRequest().decrypt(compact))
    }

    /// Mozilla only sends the sync key when the public key goes out as `keys_jwk`.
    func testSignInAsksForTheSyncKey() throws {
        let signIn = MozillaAccount.SignIn()
        let query = try XCTUnwrap(URLComponents(url: signIn.url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "keys_jwk" }?.value, signIn.keys.jwkParameter)
        XCTAssertTrue(query.contains { $0.name == "scope" && $0.value?.contains(MozillaAccount.syncScope) == true })
        XCTAssertEqual(query.first { $0.name == "access_type" }?.value, "offline")
    }

    /// RFC 8291 appendix A: a Web Push message, byte for byte.
    func testWebPushMatchesRFC8291() throws {
        func data(_ text: String) throws -> Data { try XCTUnwrap(Data(base64URL: text)) }
        let sender = try P256.KeyAgreement.PrivateKey(rawRepresentation: data("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"))
        let receiver = try P256.KeyAgreement.PrivateKey(rawRepresentation: data("q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94"))
        XCTAssertEqual(receiver.publicKey.x963Representation.base64URL, "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4")
        let auth = try data("BTBZMqHH6r4Tts7J_aSIgg")
        let plaintext = Data("When I grow up, I want to be a watermelon".utf8)
        let message = try WebPushCrypto.encrypt(plaintext, to: receiver.publicKey, authSecret: auth, sender: sender, salt: data("DGv6ra1nlYgDCS1FRnbzlw"))
        XCTAssertEqual(message.base64URL, "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")
        XCTAssertEqual(try WebPushCrypto.decrypt(message, with: receiver, authSecret: auth), plaintext)
        XCTAssertThrowsError(try WebPushCrypto.decrypt(message, with: .init(), authSecret: auth))
    }

    /// A tab sent to this device opens here: the keys in the device list, sealed with the sync
    /// key, then a payload made the way Firefox makes it.
    func testSendTabRoundTrip() throws {
        let syncKey = SyncKeyBundle.random()
        let keys = SendTab.Keys.make()
        let listed = try keys.commandData(syncKey: syncKey, keyID: "1-YWJj")
        let url = URL(string: "https://example.com/page")!
        let payload = try SendTab.payload(url: url, title: "Example", to: listed, syncKey: syncKey, keyID: "1-YWJj")
        let page = try SendTab.page(from: payload, keys: keys)
        XCTAssertEqual(page.url, url)
        XCTAssertEqual(page.title, "Example")
        XCTAssertThrowsError(try SendTab.payload(url: url, title: "", to: listed, syncKey: syncKey, keyID: "2-bmV3"), "keys from an older sync key")
        // Firefox names the key by its fingerprint in hex.
        XCTAssertEqual(SendTab.kid("1573930172878-qaNBKVZcofqGMUHwiTuIQw"), "a9a34129565ca1fa863141f0893b8843")
    }

    func testRecordsRoundTripAndRejectTampering() throws {
        let bundle = SyncKeyBundle.random()
        let payload = try bundle.encrypt(Data(#"{"id":"abc","title":"Hi"}"#.utf8))
        XCTAssertEqual(try bundle.decrypt(payload), Data(#"{"id":"abc","title":"Hi"}"#.utf8))
        XCTAssertThrowsError(try SyncKeyBundle.random().decrypt(payload))

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: String])
        object["ciphertext"] = Data.secureRandom(32).base64EncodedString()
        let tampered = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        XCTAssertThrowsError(try bundle.decrypt(tampered))

        let kSync = Data.secureRandom(64)
        let fromKey = try XCTUnwrap(SyncKeyBundle(syncKey: kSync))
        XCTAssertEqual(fromKey.encryption, kSync.prefix(32))
        XCTAssertEqual(SyncKeyBundle(base64Pair: fromKey.base64Pair), fromKey)
    }

    func testGUIDsLookLikeFirefoxs() {
        let guid = SyncGUID.make()
        XCTAssertEqual(guid.count, 12)
        XCTAssertTrue(guid.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    // MARK: Bookmarks

    private func bookmark(_ title: String, _ url: String, parent: String) -> SyncBookmarkNode {
        SyncBookmarkNode(kind: .bookmark, title: title, url: url, parent: parent)
    }

    private func folder(_ title: String, parent: String, _ children: [String]) -> SyncBookmarkNode {
        SyncBookmarkNode(kind: .folder, title: title, parent: parent, children: children)
    }

    private func roots(_ children: [String: [String]] = [:]) -> SyncBookmarkTree {
        var tree = SyncBookmarkTree()
        for root in BookmarkMerge.roots { tree[root] = folder(root, parent: "places", children[root] ?? []) }
        return tree
    }

    /// Signing in with bookmarks imported from Zen earlier: the same bookmarks aren't doubled,
    /// and Firefox's other folders show up at the end of the bar.
    func testFirstSyncMatchesBookmarksTuffAlreadyHas() {
        let shared = Bookmark(title: "Example", url: URL(string: "https://example.com/")!)
        let mine = Bookmark(title: "Mine", url: URL(string: "https://mine.example/")!)
        var ids: [UUID: String] = [:]
        let local = BookmarkMerge.localTree([shared, mine], base: [:], ids: &ids)

        var remote = roots(["toolbar": ["remoteExampl"], "menu": ["menuItem0001"]])
        remote["remoteExampl"] = bookmark("Example", "https://example.com/", parent: "toolbar")
        remote["menuItem0001"] = bookmark("Menu page", "https://menu.example/", parent: "menu")

        let renames = BookmarkMerge.duplicates(base: [:], local: local, remote: remote)
        XCTAssertEqual(renames[ids[shared.id]!], "remoteExampl")
        let merged = BookmarkMerge.merge(base: [:], local: BookmarkMerge.renamed(local, renames), remote: remote)
        for (uuid, guid) in ids { if let new = renames[guid] { ids[uuid] = new } }

        XCTAssertEqual(merged["toolbar"]?.children.count, 2)
        XCTAssertEqual(merged["toolbar"]?.children.first, "remoteExampl")
        let list = BookmarkMerge.tuffList(merged, previous: [shared, mine], ids: &ids)
        XCTAssertEqual(list.map(\.displayTitle), ["Example", "Mine", "Bookmarks Menu"])
        XCTAssertEqual(list[0].id, shared.id, "the Tuff bookmark keeps its identity")
        XCTAssertEqual(list[2].children.map(\.title), ["Menu page"])
    }

    func testChangesFromBothSidesAreKept() {
        var base = roots(["toolbar": ["a", "b"]])
        base["a"] = bookmark("A", "https://a.example/", parent: "toolbar")
        base["b"] = bookmark("B", "https://b.example/", parent: "toolbar")

        // Here: renamed A, added C at the end. There: deleted B, added D at the start.
        var local = base
        local["a"]!.title = "A renamed"
        local["c"] = bookmark("C", "https://c.example/", parent: "toolbar")
        local["toolbar"]!.children = ["a", "b", "c"]
        var remote = base
        remote["b"] = nil
        remote["d"] = bookmark("D", "https://d.example/", parent: "toolbar")
        remote["toolbar"]!.children = ["d", "a"]

        let merged = BookmarkMerge.merge(base: base, local: local, remote: remote)
        XCTAssertEqual(merged["toolbar"]?.children, ["d", "a", "c"])
        XCTAssertEqual(merged["a"]?.title, "A renamed")
        XCTAssertNil(merged["b"])
    }

    func testServerWinsWhenBothChangedTheSameBookmark() {
        var base = roots(["toolbar": ["a"]])
        base["a"] = bookmark("A", "https://a.example/", parent: "toolbar")
        var local = base, remote = base
        local["a"]!.title = "Here"
        remote["a"]!.title = "There"
        XCTAssertEqual(BookmarkMerge.merge(base: base, local: local, remote: remote)["a"]?.title, "There")
    }

    func testDeletingAFolderElsewhereKeepsWhatWasAddedToItHere() {
        var base = roots(["toolbar": ["f"]])
        base["f"] = folder("F", parent: "toolbar", [])
        var local = base
        local["n"] = bookmark("New", "https://new.example/", parent: "f")
        local["f"]!.children = ["n"]
        var remote = base
        remote["f"] = nil
        remote["toolbar"]!.children = []

        let merged = BookmarkMerge.merge(base: base, local: local, remote: remote)
        XCTAssertNil(merged["f"])
        XCTAssertEqual(merged["n"]?.parent, "toolbar")
        XCTAssertEqual(merged["toolbar"]?.children, ["n"])
    }

    /// Tuff has no separators; one on the server stays where it is when Tuff's bookmarks are
    /// turned back into a tree.
    func testSeparatorsSurviveARoundTripThroughTuff() throws {
        var base = roots(["toolbar": ["a", "sep", "b"]])
        base["a"] = bookmark("A", "https://a.example/", parent: "toolbar")
        base["sep"] = try XCTUnwrap(BookmarkMerge.node(from: ["id": "sep", "type": "separator", "parentid": "toolbar", "pos": 1]))
        base["b"] = bookmark("B", "https://b.example/", parent: "toolbar")
        XCTAssertEqual(base["sep"]?.kind, .separator)

        // From the server, the separator shows in Tuff.
        var ids: [UUID: String] = [:]
        let shown = BookmarkMerge.tuffList(base, previous: [], ids: &ids)
        XCTAssertEqual(shown.map(\.isSeparator), [false, true, false])

        // And comes back as itself.
        let local = BookmarkMerge.localTree(shown, base: base, ids: &ids)
        XCTAssertEqual(local["toolbar"]?.children, ["a", "sep", "b"])
        let merged = BookmarkMerge.merge(base: base, local: local, remote: base)
        XCTAssertEqual(merged, base)
        XCTAssertEqual(BookmarkMerge.tuffList(merged, previous: shown, ids: &ids).map(\.id), shown.map(\.id))
    }

    /// After updating, the server's separators (which older Tuffs kept hidden) aren't taken as
    /// deleted here; one the user removes after it showed up is.
    func testSeparatorsTuffNeverShowedArentDeleted() throws {
        var base = roots(["toolbar": ["a", "sep", "b"]])
        base["a"] = bookmark("A", "https://a.example/", parent: "toolbar")
        base["sep"] = SyncBookmarkNode(kind: .separator, title: "", parent: "toolbar")
        base["b"] = bookmark("B", "https://b.example/", parent: "toolbar")
        // What an older Tuff had: the two pages, no separator and no ID for it.
        let a = Bookmark(title: "A", url: URL(string: "https://a.example/")!)
        let b = Bookmark(title: "B", url: URL(string: "https://b.example/")!)
        var ids: [UUID: String] = [a.id: "a", b.id: "b"]

        let local = BookmarkMerge.localTree([a, b], base: base, ids: &ids)
        XCTAssertEqual(local["toolbar"]?.children, ["a", "sep", "b"])
        let merged = BookmarkMerge.merge(base: base, local: local, remote: base)
        XCTAssertEqual(merged, base, "nothing to upload, nothing deleted")
        let shown = BookmarkMerge.tuffList(merged, previous: [a, b], ids: &ids)
        XCTAssertEqual(shown.map(\.isSeparator), [false, true, false])
        XCTAssertEqual(ids[shown[1].id], "sep")

        // Now the user removes it.
        let removed = BookmarkMerge.localTree([shown[0], shown[2]], base: merged, ids: &ids)
        XCTAssertEqual(removed["toolbar"]?.children, ["a", "b"])
        let after = BookmarkMerge.merge(base: merged, local: removed, remote: merged)
        XCTAssertNil(after["sep"])
    }

    /// A record that doesn't decrypt keeps `lastSync` just before it, so the next sync fetches it
    /// again, until it has failed `maxDecryptTries` times.
    func testUndecryptableRecordsAreFetchedAgainButNotForever() {
        let records = [
            SyncRecord(id: "good", modified: 1000.50, payload: ""),
            SyncRecord(id: "bad", modified: 1000.30, payload: ""),
            SyncRecord(id: "late", modified: 1001.00, payload: ""),
        ]
        var tries: [String: Int] = [:]
        var held = 0.0
        for attempt in 1..<SyncManager.maxDecryptTries {
            let result = SyncManager.holdBack(1002, records: records, decrypted: ["good", "late"], previous: 900, tries: tries)
            XCTAssertEqual(result.lastSync, 1000.29, accuracy: 0.0001)
            XCTAssertEqual(result.tries, ["bad": attempt])
            XCTAssertLessThan(result.lastSync, 1000.30, "the server is asked for records newer than this, so it comes again")
            tries = result.tries
            held = result.lastSync
        }
        XCTAssertGreaterThan(held, 900)
        let last = SyncManager.holdBack(1002, records: records, decrypted: ["good", "late"], previous: 900, tries: tries)
        XCTAssertEqual(last.lastSync, 1002)
        XCTAssertTrue(last.tries.isEmpty)
        XCTAssertEqual(last.gaveUp, 1)

        let fine = SyncManager.holdBack(1002, records: records, decrypted: ["good", "bad", "late"], previous: 900, tries: [:])
        XCTAssertEqual(fine.lastSync, 1002)
        XCTAssertTrue(fine.tries.isEmpty)
    }

    /// A separator made in Tuff (by an extension) stays and goes up as Firefox's separator record.
    func testASeparatorMadeInTuffUploadsAsASeparator() throws {
        let a = Bookmark(title: "A", url: URL(string: "https://a.example/")!)
        let line = Bookmark(title: "", url: nil, separator: true)
        let b = Bookmark(title: "B", url: URL(string: "https://b.example/")!)
        let base = roots()
        var ids: [UUID: String] = [:]
        let local = BookmarkMerge.localTree([a, line, b], base: base, ids: &ids)
        let guid = try XCTUnwrap(ids[line.id])
        let merged = BookmarkMerge.merge(base: base, local: local, remote: base)
        XCTAssertEqual(merged["toolbar"]?.children, [ids[a.id]!, guid, ids[b.id]!])

        let record = BookmarkMerge.record(guid, merged[guid]!, in: merged, existing: nil)
        XCTAssertEqual(record["type"] as? String, "separator")
        XCTAssertEqual(record["pos"] as? Int, 1)
        XCTAssertEqual(record["parentid"] as? String, "toolbar")

        let list = BookmarkMerge.tuffList(merged, previous: [a, line, b], ids: &ids)
        XCTAssertEqual(list.map(\.id), [a.id, line.id, b.id])
        XCTAssertTrue(list[1].isSeparator)
    }

    func testRecordsCarryWhatFirefoxExpects() {
        var tree = roots(["toolbar": ["f"]])
        tree["f"] = folder("Folder", parent: "toolbar", ["x"])
        tree["x"] = bookmark("X", "https://x.example/", parent: "f")
        let record = BookmarkMerge.record("x", tree["x"]!, in: tree, existing: ["tags": ["kept"]])
        XCTAssertEqual(record["type"] as? String, "bookmark")
        XCTAssertEqual(record["bmkUri"] as? String, "https://x.example/")
        XCTAssertEqual(record["parentid"] as? String, "f")
        XCTAssertEqual(record["parentName"] as? String, "Folder")
        XCTAssertEqual(record["tags"] as? [String], ["kept"])
        XCTAssertNotNil(record["dateAdded"])
        XCTAssertEqual(BookmarkMerge.record("f", tree["f"]!, in: tree, existing: nil)["children"] as? [String], ["x"])
    }

    // MARK: Uploads

    /// Records over the per-record limit are reported rather than dropped silently, and more than
    /// a batch's worth go in further batches instead of being cut off.
    func testUploadPlanReportsOversizedAndKeepsOverflow() {
        var limits = SyncStorage.Limits()
        limits.maxPostRecords = 2
        limits.maxTotalRecords = 3
        limits.maxRecordPayloadBytes = 10
        let records = (0 ..< 7).map { SyncUpload(id: "r\($0)", payload: "x") } + [SyncUpload(id: "big", payload: String(repeating: "y", count: 11))]
        let plan = SyncStorage.plan(records, limits: limits)
        XCTAssertEqual(plan.tooBig, ["big"])
        XCTAssertEqual(plan.batches.map { $0.map(\.count) }, [[2, 1], [2, 1], [1]])
        XCTAssertEqual(plan.batches.flatMap { $0.flatMap { $0.map(\.id) } }, (0 ..< 7).map { "r\($0)" })
    }

    /// Restoring an older backup resets the restored Sync engines' mirrors and lastSync timestamps
    /// while preserving GUID maps so the next sync merges instead of deleting newer server items.
    func testResetForRestoreClearsMirrorsAndKeepsGUIDMaps() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-sync-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bmID = UUID(), loginID = UUID(), spaceID = UUID()
        var state = SyncState()
        state.bookmarkIDs = [bmID: "bm-guid"]
        state.bookmarkMirror = ["bm-guid": "{\"id\":\"bm-guid\"}"]
        state.loginIDs = [loginID: "{login-guid}"]
        state.loginMirror = ["{login-guid}": "{\"id\":\"{login-guid}\"}"]
        state.historyGUIDs = ["https://a.example/": "hist-guid"]
        state.historySynced = ["https://a.example/": 500]
        state.historyRemoved = ["old-guid"]
        state.sidebar = SidebarSync.Memory(
            ids: [spaceID: "space-guid"],
            mirror: ["space-guid": "{\"id\":\"space-guid\"}"],
            local: ["space-guid": "digest-1"],
            appearance: [:]
        )
        state.extensionStorageGUIDs = ["ext-1": "ext-guid"]
        state.extensionStorageMirror = ["ext-guid": "{\"id\":\"ext-guid\"}"]
        for kind in SyncKind.allCases {
            state.engines[kind.rawValue] = SyncState.Engine(syncID: "sid-\(kind.rawValue)", lastSync: 1234.5)
        }

        let vault = SealedFolder(folder: dir)
        vault.write(try JSONEncoder().encode(state), to: "state.sealed")

        // Restore only bookmarks, passwords and spaces (leave history and extensions untouched).
        SyncManager.resetForRestore([.bookmarks, .passwords, .spaces], folder: dir)

        let reloaded = try JSONDecoder().decode(SyncState.self, from: try XCTUnwrap(vault.read("state.sealed")))
        // Mirrors and local digests cleared; lastSync reset to 0; GUID maps & syncIDs kept.
        XCTAssertTrue(reloaded.bookmarkMirror.isEmpty)
        XCTAssertEqual(reloaded.bookmarkIDs, [bmID: "bm-guid"])
        XCTAssertEqual(reloaded.engines[SyncKind.bookmarks.rawValue]?.lastSync, 0)
        XCTAssertEqual(reloaded.engines[SyncKind.bookmarks.rawValue]?.syncID, "sid-bookmarks")

        XCTAssertTrue(reloaded.loginMirror.isEmpty)
        XCTAssertEqual(reloaded.loginIDs, [loginID: "{login-guid}"])
        XCTAssertEqual(reloaded.engines[SyncKind.passwords.rawValue]?.lastSync, 0)

        XCTAssertEqual(reloaded.sidebar?.mirror, [:])
        XCTAssertEqual(reloaded.sidebar?.local, [:])
        XCTAssertEqual(reloaded.sidebar?.ids, [spaceID: "space-guid"])
        XCTAssertEqual(reloaded.engines[SyncKind.spaces.rawValue]?.lastSync, 0)

        // Unrestored engines are unaffected.
        XCTAssertEqual(reloaded.historySynced["https://a.example/"], 500)
        XCTAssertEqual(reloaded.historyRemoved, ["old-guid"])
        XCTAssertEqual(reloaded.engines[SyncKind.history.rawValue]?.lastSync, 1234.5)
        XCTAssertEqual(reloaded.extensionStorageMirror?["ext-guid"], "{\"id\":\"ext-guid\"}")
        XCTAssertEqual(reloaded.engines[SyncKind.extensionStorage.rawValue]?.lastSync, 1234.5)
    }

    @MainActor
    func testSyncSettingsGettersTrackObservation() {
        final class Flag: @unchecked Sendable { var set = false }
        let sync = SyncManager.shared
        let priorEnabled = Dictionary(uniqueKeysWithValues: SyncKind.allCases.map { ($0, sync.isEnabled($0)) })
        let priorOpenTabs = sync.includesOpenTabs
        let priorProfile = sync.profileID
        defer {
            for (kind, on) in priorEnabled { sync.setEnabled(kind, on) }
            sync.includesOpenTabs = priorOpenTabs
            sync.profileID = priorProfile
        }

        for kind in SyncKind.allCases { sync.setEnabled(kind, false) }
        for kind in SyncKind.allCases {
            let changed = Flag()
            let before = withObservationTracking {
                sync.isEnabled(kind)
            } onChange: {
                changed.set = true
            }
            XCTAssertFalse(before, kind.rawValue)
            sync.setEnabled(kind, true)
            XCTAssertTrue(changed.set, "isEnabled(\(kind.rawValue)) must register observation")
            XCTAssertTrue(sync.isEnabled(kind), kind.rawValue)
        }

        sync.includesOpenTabs = false
        let openTabsChanged = Flag()
        _ = withObservationTracking { sync.includesOpenTabs } onChange: { openTabsChanged.set = true }
        sync.includesOpenTabs = true
        XCTAssertTrue(openTabsChanged.set)

        let nextProfile = UUID()
        let profileChanged = Flag()
        _ = withObservationTracking { sync.profileID } onChange: { profileChanged.set = true }
        sync.profileID = nextProfile
        XCTAssertTrue(profileChanged.set)
    }
}
