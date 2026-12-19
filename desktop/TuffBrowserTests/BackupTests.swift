import XCTest
import WebKit
@testable import Tuff

private extension PasswordStore.Opened {
    var logins: [String] {
        if case let .opened(vault, _, _) = self { return vault.logins.map(\.password) }
        return []
    }
}

/// Backup files: password protection, what a backup without open tabs keeps, cookies, and
/// refusing files that aren't backups.
final class BackupTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func testSetAsideDamagedPlanAllowsNextLaunch() throws {
        let pending = folder.appendingPathComponent("PendingRestore")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let damaged = Data("unreadable".utf8)
        try damaged.write(to: pending.appendingPathComponent("plan.json"))
        XCTAssertThrowsError(try BackupRestore.applyPendingFiles(in: folder))
        let saved = try BackupRestore.setAside(in: folder)
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("plan.json")), damaged)
        try BackupRestore.applyPendingFiles(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
    }

    func testCancelInterruptedRestorePutsBackOriginalFiles() throws {
        let fm = FileManager.default
        let pending = folder.appendingPathComponent("PendingRestore")
        let before = folder.appendingPathComponent("Before Restore")
        for dir in [pending, before] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let plan = #"{"items":["history"],"replace":["history.json"],"started":true,"completed":["history.json"],"present":["history.json"]}"#
        try Data(plan.utf8).write(to: pending.appendingPathComponent("plan.json"))
        try Data("old".utf8).write(to: before.appendingPathComponent("history.json"))
        try Data("new".utf8).write(to: folder.appendingPathComponent("history.json"))
        let saved = try BackupRestore.setAside(in: folder)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("history.json")), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("files/history.json")), Data("new".utf8))
        try BackupRestore.applyPendingFiles(in: folder)
    }

    func testFailedSettingsImportRetainsInputAndPlan() throws {
        let settings = folder.appendingPathComponent("settings.json")
        let plan = folder.appendingPathComponent("plan.json")
        try Data("bad settings".utf8).write(to: settings)
        try Data("plan".utf8).write(to: plan)
        XCTAssertThrowsError(try BackupRestore.applyPendingSettings(in: folder))
        XCTAssertEqual(try Data(contentsOf: settings), Data("bad settings".utf8))
        XCTAssertEqual(try Data(contentsOf: plan), Data("plan".utf8))
    }

    func testMissingStagedFileDoesNotCountAsAlreadyRestored() throws {
        let pending = folder.appendingPathComponent("PendingRestore")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let plan = pending.appendingPathComponent("plan.json")
        try Data(#"{"items":[],"replace":["a"],"present":["a"]}"#.utf8).write(to: plan)
        let current = folder.appendingPathComponent("a")
        try Data("original".utf8).write(to: current)
        XCTAssertThrowsError(try BackupRestore.applyPendingFiles(in: folder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.path))
        XCTAssertEqual(try Data(contentsOf: current), Data("original".utf8))
    }

    func testFailedRestoreKeepsPlanAndResumesAtUnfinishedFile() throws {
        let fm = FileManager.default
        let pending = folder.appendingPathComponent("PendingRestore")
        let files = pending.appendingPathComponent("files")
        let kept = folder.appendingPathComponent("Before Restore")
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        let plan = pending.appendingPathComponent("plan.json")
        try Data(#"{"items":[],"replace":["a","blocked/b"],"present":["a","blocked/b"],"started":true}"#.utf8).write(to: plan)
        try fm.createDirectory(at: files.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        let staged = files.appendingPathComponent("blocked/b")
        try Data("new".utf8).write(to: staged)
        try Data("first".utf8).write(to: files.appendingPathComponent("a"))
        try Data("original".utf8).write(to: folder.appendingPathComponent("a"))
        let blocker = folder.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        XCTAssertThrowsError(try BackupRestore.applyPendingFiles(in: folder))
        XCTAssertTrue(fm.fileExists(atPath: plan.path))
        XCTAssertEqual(try Data(contentsOf: staged), Data("new".utf8))
        try fm.removeItem(at: blocker)
        try BackupRestore.applyPendingFiles(in: folder)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("blocked/b")), Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("a")), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a")), Data("first".utf8))
        XCTAssertFalse(fm.fileExists(atPath: pending.path))
    }

    func testRestoringPasswordsKeepsTheKeychainKeyOfTheVaultItReplaces() throws {
        let fm = FileManager.default
        let profile = UUID()
        let keychain = MockVaultKeyBackend()
        let current = PasswordStore(folder: folder, keychain: keychain)
        current.save(origin: "https://old.example", username: "me", password: "old", profile: profile)
        current.flush()
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("passwords.key").path))

        // A backup's vault, sealed under a key of its own, waiting to replace this one; the restore
        // stops at a later file.
        let pending = folder.appendingPathComponent("PendingRestore")
        let files = pending.appendingPathComponent("files")
        let other = folder.appendingPathComponent("other")
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let backedUp = PasswordStore(folder: other, keychain: nil)
        backedUp.save(origin: "https://new.example", username: "me", password: "new", profile: profile)
        backedUp.flush()
        for name in ["passwords.sealed", "passwords.key"] {
            try fm.copyItem(at: other.appendingPathComponent(name), to: files.appendingPathComponent(name))
        }
        try fm.createDirectory(at: files.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: files.appendingPathComponent("blocked/b"))
        try Data().write(to: folder.appendingPathComponent("blocked"))
        let replace = #"["passwords.sealed","passwords.key","blocked/b"]"#
        try Data(#"{"items":["passwords"],"replace":\#(replace),"present":\#(replace)}"#.utf8).write(to: pending.appendingPathComponent("plan.json"))

        keychain.unavailableStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try BackupRestore.applyPendingFiles(in: folder, keychain: { _ in keychain }),
                             "a locked Keychain stops the restore before it replaces anything")
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("Before Restore/passwords.sealed").path))
        keychain.unavailableStatus = nil
        XCTAssertEqual(PasswordStore(folder: folder, keychain: keychain).logins.map(\.password), ["old"])

        XCTAssertThrowsError(try BackupRestore.applyPendingFiles(in: folder, keychain: { _ in keychain }))
        let before = folder.appendingPathComponent("Before Restore")
        XCTAssertEqual(PasswordStore.open(file: before.appendingPathComponent("passwords.sealed"),
                                          keyFile: before.appendingPathComponent("passwords.key")).logins, ["old"],
                       "the replaced vault opens with the key kept beside it")
        // Opening the restored vault puts its key in the Keychain in place of the old one.
        XCTAssertEqual(PasswordStore(folder: folder, keychain: keychain).logins.map(\.password), ["new"])

        try BackupRestore.setAside(in: folder)
        XCTAssertEqual(PasswordStore(folder: folder, keychain: keychain).logins.map(\.password), ["old"],
                       "rolling back brings back a vault that still opens")
    }

    func testPasswordProtectionRoundTrip() throws {
        let plain = Data("PK-pretend-zip".utf8)
        let sealed = try BackupCrypto.seal(plain, password: "correct horse")
        XCTAssertTrue(BackupCrypto.isProtected(sealed))
        XCTAssertNil(sealed.range(of: plain), "the contents must not be readable in the file")
        XCTAssertEqual(try BackupCrypto.open(sealed, password: "correct horse"), plain)
    }

    func testWrongPasswordIsRefused() throws {
        let sealed = try BackupCrypto.seal(Data("secret".utf8), password: "one")
        XCTAssertThrowsError(try BackupCrypto.open(sealed, password: "two")) { error in
            guard case BackupError.wrongPassword = error else { return XCTFail("\(error)") }
        }
    }

    func testSessionWithoutOpenTabsKeepsSpacesAndPinned() throws {
        let session = """
        {"spaces":[{"id":"A","name":"Home","pinned":[{"id":"P"}],"tabs":[{"id":"T1"},{"id":"T2"}],"selected":"T1"}],
         "profiles":[{"id":"X","name":"Personal"}],"currentSpace":0,"sidebarVisible":true,"closedTabs":[{"url":"https://a.example"}]}
        """
        let stripped = try BackupSession.filtered(Data(session.utf8), keepTabs: false)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
        let space = try XCTUnwrap((root["spaces"] as? [[String: Any]])?.first)
        XCTAssertEqual((space["tabs"] as? [Any])?.count, 0)
        XCTAssertEqual((space["pinned"] as? [Any])?.count, 1)
        XCTAssertEqual(space["name"] as? String, "Home")
        XCTAssertNil(root["closedTabs"])
        XCTAssertEqual((root["profiles"] as? [Any])?.count, 1)
    }

    func testHistoryExclusionsCoverEveryWindowAndPinnedFolder() throws {
        let session = """
        {"spaces":[{"tabs":[{"url":"open","historyStored":true}],
        "pinnedItems":[{"folder":{"tabs":[{"url":"pin","history":"secret"}]}}]}],
        "profiles":[{"favorites":[{"historyStored":true,"history":"secret"}]}],
        "closedWindows":[{"spaces":[{"tabs":[{"url":"secret"}]}]}],"archivedTabs":[{"url":"secret"}],"windows":[{"spaces":[{"tabs":[{"url":"other"}]}],
        "closedTabs":[{"sessionState":"secret"}],"archivedTabs":[{"url":"secret"}]}]}
        """
        for keepTabs in [true, false] {
            let data = try BackupSession.filtered(Data(session.utf8), keepTabs: keepTabs)
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("secret"))
            XCTAssertFalse(text.contains("historyStored"))
            XCTAssertTrue(text.contains("pin"))
            XCTAssertEqual(text.contains("other"), keepTabs)
            XCTAssertEqual(text.contains("open"), keepTabs)
        }
        XCTAssertFalse(BackupSession.include("SessionHistory", items: [.spaces, .tabs]))
        XCTAssertFalse(BackupSession.include("SessionHistory", items: [.spaces, .history]))
        XCTAssertTrue(BackupSession.include("SessionHistory", items: [.spaces, .tabs, .history]))
        XCTAssertThrowsError(try BackupSession.filtered(Data("bad".utf8), keepTabs: false))
    }

    @MainActor
    func testCookieReplacementFinishesBeforeNavigationCanResume() async throws {
        let profile = Profile(name: "Test", icon: "", privateStore: .nonPersistent())
        let store = profile.dataStore.httpCookieStore
        func cookie(_ name: String, _ value: String) throws -> HTTPCookie {
            try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: value, .domain: "example.com", .path: "/"]))
        }
        await store.setCookie(try cookie("account", "old"))
        await store.setCookie(try cookie("oldOnly", "yes"))
        let set = BackupCookieSet(profile: profile.id, shared: false, cookies: [BackupCookie(try cookie("account", "new"))])
        await BackupRestore.replaceCookies([set], in: [profile])
        let cookies = await store.allCookies()
        XCTAssertEqual(cookies.map(\.value), ["new"])
    }

    func testCookieSurvivesRoundTrip() throws {
        let original = try XCTUnwrap(HTTPCookie(properties: [
            .name: "sid", .value: "abc", .domain: ".example.com", .path: "/", .secure: "TRUE",
            .expires: Date().addingTimeInterval(3600), HTTPCookiePropertyKey("HttpOnly"): "TRUE",
        ]))
        let data = try JSONEncoder().encode(BackupCookie(original))
        let restored = try XCTUnwrap(try JSONDecoder().decode(BackupCookie.self, from: data).httpCookie)
        XCTAssertEqual(restored.name, "sid")
        XCTAssertEqual(restored.value, "abc")
        XCTAssertEqual(restored.domain, ".example.com")
        XCTAssertTrue(restored.isSecure)
        XCTAssertTrue(restored.isHTTPOnly)
    }

    func testExpiredCookieIsNotRestored() throws {
        let old = try XCTUnwrap(HTTPCookie(properties: [
            .name: "old", .value: "x", .domain: "example.com", .path: "/", .expires: Date().addingTimeInterval(-60),
        ]))
        XCTAssertNil(BackupCookie(old).httpCookie)
    }

    func testOpenTabsNeedSpaces() {
        XCTAssertEqual(BackupItem.tabs.requires, .spaces)
        XCTAssertNil(BackupItem.spaces.requires)
        XCTAssertTrue(BackupItem.passwords.isSensitive)
        XCTAssertFalse(BackupItem.bookmarks.isSensitive)
    }

    func testNoItemsShareAFile() {
        let all = BackupItem.allCases.flatMap(\.paths)
        XCTAssertEqual(all.count, Set(all).count)
    }

    func testExtensionsKeepTheirSessionValues() {
        XCTAssertTrue(BackupItem.extensions.paths.contains("extension-session-values.json"))
    }

    func testReaderRefusesFilesThatAreNotBackups() async throws {
        let text = folder.appendingPathComponent("notes.tuffbackup")
        try Data("just some text".utf8).write(to: text)
        do {
            _ = try await BackupReader.open(text, password: nil)
            XCTFail("opened a text file")
        } catch BackupError.notABackup {}
    }

    func testReaderReadsAZipWithAManifest() async throws {
        let content = folder.appendingPathComponent("content")
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = BackupManifest(appVersion: "1.0", created: Date(), items: [.bookmarks], summaries: ["bookmarks": "3 bookmarks"], profiles: [])
        try encoder.encode(manifest).write(to: content.appendingPathComponent("manifest.json"))
        let zip = folder.appendingPathComponent("made.tuffbackup")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", content.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()

        let opened = try await BackupReader.open(zip, password: nil)
        defer { opened.discard() }
        XCTAssertEqual(opened.manifest.items, [.bookmarks])
        XCTAssertEqual(opened.manifest.summaries["bookmarks"], "3 bookmarks")

        // The same file, protected.
        let sealed = folder.appendingPathComponent("sealed.tuffbackup")
        try BackupCrypto.seal(Data(contentsOf: zip), password: "pw").write(to: sealed)
        XCTAssertTrue(BackupReader.isProtected(sealed))
        let again = try await BackupReader.open(sealed, password: "pw")
        again.discard()
        do {
            _ = try await BackupReader.open(sealed, password: "nope")
            XCTFail("opened with the wrong password")
        } catch BackupError.wrongPassword {}
    }

    private func openedBackup(files: [String: String], listed: [String]?) throws -> OpenedBackup {
        let root = folder.appendingPathComponent("opened-\(UUID().uuidString)")
        for (path, text) in files {
            let url = root.appendingPathComponent("files/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var manifest = BackupManifest(appVersion: "1.0", created: Date(), items: [.bookmarks], summaries: [:], profiles: [])
        manifest.files = listed
        return OpenedBackup(manifest: manifest, folder: root)
    }

    func testABackupMissingAFileItListsIsRefused() throws {
        let backup = try openedBackup(files: ["reading-list.json": "{}"], listed: ["bookmarks.json", "reading-list.json"])
        let staged = folder.appendingPathComponent("staged")
        XCTAssertThrowsError(try BackupRestore.stageFiles(of: backup, items: [.bookmarks], into: staged))
    }

    func testABackupWithADamagedFileIsRefused() throws {
        let backup = try openedBackup(files: ["bookmarks.json": "[{\"tit"], listed: ["bookmarks.json"])
        let staged = folder.appendingPathComponent("staged")
        XCTAssertThrowsError(try BackupRestore.stageFiles(of: backup, items: [.bookmarks], into: staged))
    }

    func testAnOlderBackupLeavesWhatItDoesntCarry() throws {
        let backup = try openedBackup(files: ["reading-list.json": "{}"], listed: nil)
        let staged = folder.appendingPathComponent("staged")
        let result = try BackupRestore.stageFiles(of: backup, items: [.bookmarks], into: staged)
        XCTAssertEqual(result.replace, ["reading-list.json"], "bookmarks.json isn't in the backup, so it isn't emptied")
        XCTAssertEqual(result.present, ["reading-list.json"])
    }

    func testABackupMadeWithNoBookmarksRestoresThat() throws {
        let backup = try openedBackup(files: ["bookmarks.json": "{}"], listed: ["bookmarks.json"])
        let staged = folder.appendingPathComponent("staged")
        let result = try BackupRestore.stageFiles(of: backup, items: [.bookmarks], into: staged)
        XCTAssertEqual(result.replace, ["bookmarks.json", "reading-list.json"])
        XCTAssertEqual(result.present, ["bookmarks.json"])
    }

    func testRestoreRequiresTheBookmarkModelIncludingNestedEntries() throws {
        let id = UUID()
        for content in ["[]", "null", #"{"bad-id":[]}"#,
                        #"{"\#(id)":[{"title":"Folder","children":[false]}]}"#] {
            let backup = try openedBackup(files: ["bookmarks.json": content], listed: ["bookmarks.json"])
            XCTAssertThrowsError(try BackupRestore.stageFiles(of: backup, items: [.bookmarks],
                into: folder.appendingPathComponent(UUID().uuidString)), content)
        }
    }

    func testSelectedTopLevelPayloadsAreRequiredBeforeRestore() throws {
        let backup = try openedBackup(files: [:], listed: [])
        for (item, name) in [(BackupItem.settings, "settings.json"), (.cookies, "cookies.json"), (.sites, "external-app-links.json")] {
            let file = backup.folder.appendingPathComponent(name)
            for bytes in [nil, Data("true".utf8)] {
                try bytes?.write(to: file)
                XCTAssertThrowsError(try BackupRestore.stageFiles(of: backup, items: [item],
                    into: folder.appendingPathComponent(UUID().uuidString)))
            }
        }
        // An unselected category never prevents recovery of the others.
        XCTAssertNoThrow(try BackupRestore.stageFiles(of: backup, items: [.bookmarks],
            into: folder.appendingPathComponent(UUID().uuidString)))
    }

    func testRestoreNeedsPortableVaultPairsThatOpen() throws {
        let backup = try openedBackup(files: [:], listed: nil)
        let files = backup.folder.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let passwords = PasswordStore(folder: files, keychain: nil)
        passwords.save(origin: "https://fixture.example", username: "user", password: "fixture", profile: UUID())
        passwords.flush()
        let autofill = AutofillStore(folder: files, keychain: nil)
        autofill.save(SavedAddress(profile: UUID(), name: "Test", line1: "1 Test"))
        autofill.flush()
        func stage() throws {
            _ = try BackupRestore.stageFiles(of: backup, items: [.passwords], into: folder.appendingPathComponent(UUID().uuidString))
        }
        try stage()
        for pair in BackupRestore.vaultKeys {
            let key = files.appendingPathComponent(pair.key)
            let original = try Data(contentsOf: key)
            try FileManager.default.removeItem(at: key)
            XCTAssertThrowsError(try stage())
            try Data(repeating: 0, count: 32).write(to: key)
            XCTAssertThrowsError(try stage())
            try original.write(to: key)
            try stage()
        }
    }

    func testOnlyExplicitlyCombinedProfilesMergeTheirCookies() throws {
        let personal = UUID(), work = UUID(), oldPersonal = UUID(), oldWork = UUID(), oldSchool = UUID()
        let manifest = BackupManifest(appVersion: "1.0", created: Date(), items: [.bookmarks, .cookies], summaries: [:], profiles: [
            .init(id: oldPersonal, name: "Personal"), .init(id: oldWork, name: "work"), .init(id: oldSchool, name: "School"), .init(id: personal, name: "Personal"),
        ])
        let current = [(id: personal, name: "Personal"), (id: work, name: "Work")]
        let map = BackupRestore.profileMap(for: manifest, restoring: [.bookmarks], into: current)
        XCTAssertEqual(map, [oldWork: work], "Two profiles are called Personal. Neither name is a unique match.")
        XCTAssertTrue(BackupRestore.profileMap(for: manifest, restoring: [.bookmarks, .spaces], into: current).isEmpty,
                      "restoring the profiles too keeps their own IDs")
        XCTAssertTrue(BackupRestore.profileMap(for: manifest, restoring: [.settings], into: current).isEmpty)

        let approved = try XCTUnwrap(BackupRestore.profileMapping(for: manifest, restoring: [.cookies], current: current,
                                                                choices: [oldPersonal: personal, oldSchool: personal]))
        XCTAssertTrue(approved.complete)
        let cookie = BackupCookie(HTTPCookie(properties: [.name: "a", .value: "1", .domain: "example.com", .path: "/"])!)
        let sets = BackupRestore.remap([
            BackupCookieSet(profile: oldPersonal, shared: true, cookies: [cookie]),
            BackupCookieSet(profile: oldSchool, shared: false, cookies: [cookie, cookie]),
            BackupCookieSet(profile: oldWork, shared: false, cookies: [cookie]),
        ], approved.map)
        XCTAssertEqual(sets.map(\.profile), [personal, work])
        XCTAssertEqual(sets.map(\.cookies.count), [3, 1], "sets for one profile are merged, not replaced by the last")
    }

    func testRestoringOnlySpacesGivesKeptDataARestoredProfile() {
        let personal = UUID(), school = UUID(), oldPersonal = UUID(), oldWork = UUID()
        let manifest = BackupManifest(appVersion: "1.0", created: Date(), items: [.spaces, .bookmarks], summaries: [:], profiles: [
            .init(id: oldPersonal, name: "Personal"), .init(id: oldWork, name: "Work"),
        ])
        let current = [(id: personal, name: "personal"), (id: school, name: "School"), (id: oldWork, name: "Work")]
        XCTAssertEqual(BackupRestore.keptProfileMap(for: manifest, restoring: [.spaces], from: current),
                       [personal: oldPersonal], "a profile the backup has keeps its data")
        XCTAssertTrue(BackupRestore.keptProfileMap(for: manifest, restoring: [.spaces, .bookmarks, .history, .passwords], from: current).isEmpty,
                      "nothing of this Tuff's is kept")
        XCTAssertTrue(BackupRestore.keptProfileMap(for: manifest, restoring: [.bookmarks], from: current).isEmpty,
                      "the profiles stay as they are")
    }

    func testUnmatchedProfilesRequireAnExplicitDestinationInBothDirections() throws {
        let home = UUID(), school = UUID(), old = UUID(), office = UUID()
        let manifest = BackupManifest(appVersion: "1", created: Date(), items: [.spaces, .passwords, .bookmarks],
                                      summaries: [:], profiles: [.init(id: old, name: "Home"), .init(id: office, name: "Office")])
        let local = [(id: home, name: "Home"), (id: school, name: "School")]
        func mapping(_ items: Set<BackupItem>, _ choices: [UUID: UUID]) throws -> BackupRestore.ProfileMapping {
            try XCTUnwrap(BackupRestore.profileMapping(for: manifest, restoring: items, current: local, choices: choices))
        }
        let kept = try mapping([.spaces, .bookmarks], [:])
        XCTAssertFalse(kept.complete)
        XCTAssertTrue(kept.keepingLocal)
        XCTAssertEqual(kept.items, [.history, .passwords])
        XCTAssertEqual(kept.map, [home: old])
        let chosen = try mapping([.spaces, .bookmarks], [school: office])
        XCTAssertTrue(chosen.complete)
        XCTAssertEqual(chosen.map[school], office)
        XCTAssertFalse(try mapping([.passwords], [office: UUID()]).complete)
        let incoming = try mapping([.passwords], [office: school])
        XCTAssertFalse(incoming.keepingLocal)
        XCTAssertEqual(incoming.items, [.passwords])
        XCTAssertEqual(incoming.map, [old: home, office: school])
    }

    func testPermissionsFromMissingProfilesAreNeverTransferred() {
        let current = UUID(), missing = UUID()
        let retained = SitePermissions.Entry(origin: "https://example.com", kind: .camera, granted: false, profileID: current)
        let orphan = SitePermissions.Entry(origin: "https://other.example", kind: .location, granted: true, profileID: missing)
        let legacy = SitePermissions.Entry(origin: "https://legacy.example", kind: .microphone, granted: true)
        let entries = BackupRestore.retainedPermissions([retained, orphan, legacy], owners: [current], original: missing)
        XCTAssertEqual(entries, [retained])
    }

    func testSessionWithoutOpenTabsKeepsUnifiedPins() throws {
        let session = """
        {"spaces":[{"id":"A","name":"Home","pinned":[],"tabs":[{"id":"P","homeURL":"https://p.example"},{"id":"T"},{"id":"F1"}],
          "tabItems":[{"tab":{"id":"P","url":"https://p.example/away","homeURL":"https://p.example"}},{"tab":{"id":"T","url":"https://t.example"}},
                      {"folder":{"id":"F","name":"Work","open":true,"tabs":[{"id":"F1","url":"https://f.example","homeURL":"https://f.example"},{"id":"F2","url":"https://open.example"}]}}]}],
         "currentSpace":0,"sidebarVisible":true}
        """
        let stripped = try BackupSession.filtered(Data(session.utf8), keepTabs: false)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: stripped) as? [String: Any])
        let space = try XCTUnwrap((root["spaces"] as? [[String: Any]])?.first)
        let items = try XCTUnwrap(space["tabItems"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2, "the pinned tab and the folder stay, the open tab goes")
        XCTAssertEqual((items[0]["tab"] as? [String: Any])?["url"] as? String, "https://p.example", "a pin goes back to its home")
        XCTAssertEqual(((items[1]["folder"] as? [String: Any])?["tabs"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["F1"],
                       "an open tab in the folder goes")
        XCTAssertEqual((space["tabs"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["P", "F1"])
    }

    @MainActor
    func testRestoredOpenTabsComeBackWithReopenTabsOff() throws {
        let saved = AppSettings.shared.general
        defer { AppSettings.shared.general = saved }
        AppSettings.shared.general.restoreSession = false
        let json = Data(#"""
        {"spaces": [{"id": "00000000-0000-0000-0000-000000000001", "name": "Home", "icon": "bookmark.fill", "colorHex": "#111827",
          "pinned": [], "tabs": [{"id": "00000000-0000-0000-0000-000000000002", "url": "https://docs.example", "title": "Docs"}]}],
         "currentSpace": 0, "sidebarVisible": true}
        """#.utf8)
        let snapshot = try JSONDecoder().decode(BrowserState.SessionSnapshot.self, from: json)

        let usual = BrowserState.makeWindow(from: .shared)
        defer { usual.tearDownAll() }
        usual.restoreWindow(snapshot)
        XCTAssertTrue(usual.currentSpace.tabs.isEmpty)

        let restored = BrowserState.makeWindow(from: .shared)
        defer { restored.tearDownAll() }
        restored.restoreWindow(snapshot, keepOpenTabs: true)
        XCTAssertEqual(restored.currentSpace.tabs.map(\.title), ["Docs"])
    }

    func testApplyingARestoreSaysWhatItBroughtBack() throws {
        let pending = folder.appendingPathComponent("PendingRestore")
        try FileManager.default.createDirectory(at: pending.appendingPathComponent("files"), withIntermediateDirectories: true)
        try Data(#"{"items":["spaces","tabs"],"replace":[]}"#.utf8).write(to: pending.appendingPathComponent("plan.json"))
        XCTAssertEqual(try BackupRestore.applyPendingFiles(in: folder), [.spaces, .tabs])
        XCTAssertEqual(try BackupRestore.applyPendingFiles(in: folder), [], "nothing waits a second time")
    }

    @MainActor
    func testUnencryptedBackupWithCredentialsRequiresConfirmation() async throws {
        XCTAssertTrue(BackupBuilder.requiresUnencryptedConfirmation(items: [.passwords], password: nil))
        XCTAssertTrue(BackupBuilder.requiresUnencryptedConfirmation(items: [.cookies], password: ""))
        XCTAssertFalse(BackupBuilder.requiresUnencryptedConfirmation(items: [.passwords, .cookies], password: "secret"))
        XCTAssertFalse(BackupBuilder.requiresUnencryptedConfirmation(items: [.bookmarks, .settings], password: nil))

        let out = folder.appendingPathComponent("unconfirmed.tuffbackup")
        do {
            try await BackupBuilder.create(items: [.passwords], to: out, password: nil)
            XCTFail("expected unencrypted credential backup without confirmation to throw")
        } catch BackupError.unencryptedSensitiveRequiresConfirmation {
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }

    func testUnsavedFilesAreTrackedPerFile() {
        let error = CocoaError(.fileWriteOutOfSpace)
        DataFile.reportSaveFailure(.spaces, file: "test-session.json", error: error)
        DataFile.reportSaveSuccess(.spaces, file: "test-link-routes.json")
        XCTAssertEqual(DataFile.unsaved(among: [.spaces, .bookmarks]), [.spaces], "another file saving doesn't clear it")
        DataFile.reportSaveSuccess(.spaces, file: "test-session.json")
        XCTAssertEqual(DataFile.unsaved(among: [.spaces]), [])
    }

    @MainActor
    func testBackupIsRefusedWhileAFileItCoversFailsToSave() async throws {
        let out = folder.appendingPathComponent("behind.tuffbackup")
        DataFile.reportSaveFailure(.bookmarks, file: "test-bookmarks.json", error: CocoaError(.fileWriteOutOfSpace))
        defer { DataFile.reportSaveSuccess(.bookmarks, file: "test-bookmarks.json") }
        do {
            try await BackupBuilder.create(items: [.bookmarks], to: out, password: "secret")
            XCTFail("a backup with bookmarks that didn't save must not be made")
        } catch BackupError.failed(let reason) {
            XCTAssertTrue(reason.contains("bookmarks"), reason)
            XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
        }
    }
}
