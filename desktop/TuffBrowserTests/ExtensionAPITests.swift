import CryptoKit
import JavaScriptCore
import WebKit
import XCTest
@testable import Tuff

final class ExtensionAPIExpansionTests: XCTestCase {

    @MainActor
    func testFailedUnpackedLoadDoesNotRegisterAnInstall() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = ExtensionManager.shared
        let id = ExtensionManager.generatedID(from: folder.path)
        defer { manager.uninstall(id: id) }
        // Reserve the same origin on a separate context. WebKit must reject the
        // second load even though the manifest and resources are valid.
        try Data(#"{"manifest_version":3,"name":"Already loaded","version":"1.0"}"#.utf8)
            .write(to: folder.appendingPathComponent("manifest.json"))
        let existing = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: folder))
        existing.baseURL = try XCTUnwrap(URL(string: "chrome-extension://\(id)/"))
        try manager.controller.load(existing)
        defer { try? manager.controller.unload(existing) }
        do {
            try await manager.performInstall(.folder(folder), confirm: false)
            XCTFail("Reported a failed load as installed")
        } catch {
            XCTAssertFalse(manager.records.contains { $0.id == id })
            XCTAssertNil(manager.contexts[id])
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("manifest.json").path))
        }
    }

    // MARK: - chrome.readingList

    func testReadingListCRUDQueryAndPersistence() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("reading-list-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        let store = ExtensionReadingList(file: file, profileProvider: { "profile-a" }, emitEvents: false)

        try store.addEntry(["url": "https://example.com/a", "title": "Article A", "hasBeenRead": false])
        try store.addEntry(["url": "https://example.com/b", "title": "Article B", "hasBeenRead": true])

        // Duplicate URL rejected.
        XCTAssertThrowsError(try store.addEntry(["url": "https://example.com/a", "title": "Dup", "hasBeenRead": false]))
        // Unsupported scheme rejected.
        XCTAssertThrowsError(try store.addEntry(["url": "ftp://example.com/x", "title": "FTP", "hasBeenRead": false]))

        // Query filtering.
        XCTAssertEqual(try store.query([:]).count, 2)
        let unread = try store.query(["hasBeenRead": false])
        XCTAssertEqual(unread.count, 1)
        XCTAssertEqual(unread[0]["url"] as? String, "https://example.com/a")
        XCTAssertEqual(unread[0]["title"] as? String, "Article A")
        XCTAssertNotNil(unread[0]["creationTime"] as? Double)
        XCTAssertNotNil(unread[0]["lastUpdateTime"] as? Double)

        let byTitle = try store.query(["title": "Article B"])
        XCTAssertEqual(byTitle.count, 1)
        XCTAssertEqual(byTitle[0]["url"] as? String, "https://example.com/b")

        // Update requires at least title or hasBeenRead.
        XCTAssertThrowsError(try store.updateEntry(["url": "https://example.com/a"]))
        try store.updateEntry(["url": "https://example.com/a", "title": "Article A (Updated)", "hasBeenRead": true])
        let updated = try store.query(["url": "https://example.com/a"])
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0]["title"] as? String, "Article A (Updated)")
        XCTAssertEqual(updated[0]["hasBeenRead"] as? Bool, true)

        // Persistence round-trip.
        let reloaded = ExtensionReadingList(file: file, profileProvider: { "profile-a" }, emitEvents: false)
        XCTAssertEqual(try reloaded.query([:]).count, 2)

        // Remove entry and verify error on second remove.
        try reloaded.removeEntry(["url": "https://example.com/b"])
        XCTAssertEqual(try reloaded.query([:]).count, 1)
        XCTAssertThrowsError(try reloaded.removeEntry(["url": "https://example.com/b"]))
    }

    // MARK: - chrome.ttsEngine

    func testTTSEngineVoicesAndLifecycle() throws {
        let tts = ExtensionTTS.shared
        let extID = "tts-test-\(UUID().uuidString)"
        defer { tts.extensionUnloaded(extID) }

        tts.extensionLoaded(extID, manifest: [
            "tts_engine": [
                "voices": [
                    ["voice_name": "Tuff Static Voice", "lang": "en-US", "event_types": ["start", "end"]],
                ],
            ],
        ])
        XCTAssertEqual(tts.engineVoices[extID]?.map(\.voiceName), ["Tuff Static Voice"])

        // updateVoices replaces the extension's voice list.
        tts.updateVoices([
            ["voiceName": "Custom Voice", "lang": "en-GB", "remote": true, "eventTypes": ["start", "word", "end"]],
        ], extensionID: extID)
        XCTAssertEqual(tts.engineVoices[extID]?.map(\.voiceName), ["Custom Voice"])

        // getVoices includes custom engine voices.
        let voicesExp = expectation(description: "getVoices")
        var fetchedVoices: [[String: Any]] = []
        tts.getVoices { result in
            fetchedVoices = result as? [[String: Any]] ?? []
            voicesExp.fulfill()
        }
        wait(for: [voicesExp], timeout: 2)
        XCTAssertTrue(fetchedVoices.contains { ($0["voiceName"] as? String) == "Custom Voice" && ($0["extensionId"] as? String) == extID })

        // speak routes to the matching engine voice.
        let speakExp = expectation(description: "speak")
        tts.speak(options: ["utterance": "Hello world", "voiceName": "Custom Voice"], extensionID: "caller-ext", finish: { _ in
            speakExp.fulfill()
        }, fail: { error in
            XCTFail("speak failed: \(error)")
            speakExp.fulfill()
        })
        wait(for: [speakExp], timeout: 2)

        let active = try XCTUnwrap(tts.activeEngineSpeech)
        XCTAssertEqual(active.engineExtensionID, extID)
        XCTAssertEqual(active.callerExtensionID, "caller-ext")

        // Wrong extension cannot send events for another engine's request.
        XCTAssertThrowsError(try tts.sendTtsEvent(requestID: active.requestID, event: ["type": "start"], from: "other-ext"))

        // Non-terminal event keeps speech active; terminal event clears it.
        try tts.sendTtsEvent(requestID: active.requestID, event: ["type": "start", "charIndex": 0], from: extID)
        XCTAssertNotNil(tts.activeEngineSpeech)
        try tts.sendTtsEvent(requestID: active.requestID, event: ["type": "end", "charIndex": 11], from: extID)
        XCTAssertNil(tts.activeEngineSpeech)
    }

    // MARK: - chrome.userScripts world config & execute

    func testUserScriptsWorldConfigurations() throws {
        let scripts = ExtensionContentScripts.shared
        let extID = "us-world-\(UUID().uuidString)"
        defer { scripts.extensionUnloaded(extID) }

        XCTAssertTrue(scripts.getWorldConfigurations(extensionID: extID).isEmpty)

        // Reserved underscore prefix is rejected.
        XCTAssertThrowsError(try scripts.configureWorld(["worldId": "_reserved"], extensionID: extID))

        try scripts.configureWorld(["csp": "script-src 'self'", "messaging": true], extensionID: extID)
        try scripts.configureWorld(["worldId": "sandbox", "messaging": false], extensionID: extID)

        let configs = scripts.getWorldConfigurations(extensionID: extID)
        XCTAssertEqual(configs.count, 2)
        XCTAssertNil(configs[0]["worldId"])
        XCTAssertEqual(configs[0]["messaging"] as? Bool, true)
        XCTAssertEqual(configs[0]["csp"] as? String, "script-src 'self'")
        XCTAssertEqual(configs[1]["worldId"] as? String, "sandbox")
        XCTAssertEqual(configs[1]["messaging"] as? Bool, false)

        try scripts.resetWorldConfiguration(worldID: "sandbox", extensionID: extID)
        XCTAssertEqual(scripts.getWorldConfigurations(extensionID: extID).count, 1)

        try scripts.resetWorldConfiguration(worldID: nil, extensionID: extID)
        XCTAssertTrue(scripts.getWorldConfigurations(extensionID: extID).isEmpty)
    }

    @MainActor
    func testUserScriptsExecuteInMainAndIsolatedWorldsWithMessaging() async throws {
        let extID = "us-exec-\(UUID().uuidString)"
        let browser = BrowserState.makeIncognito()
        let tab = browser.newTab(url: nil, select: true)
        defer {
            ExtensionContentScripts.shared.extensionUnloaded(extID)
            tab.tearDown()
        }

        tab.wake()
        let webView = try XCTUnwrap(tab.webView)
        webView.loadHTMLString("<!doctype html><html><body><script>window.pageSecret = 42;</script></body></html>", baseURL: URL(string: "https://example.com/")!)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let v = try? await webView.evaluateJavaScript("window.pageSecret") as? Int, v == 42 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // MAIN world sees pageSecret.
        let mainResult: Any? = try await withCheckedThrowingContinuation { cont in
            ExtensionContentScripts.shared.execute(
                in: ExtensionTargetPage(tab),
                details: ["world": "MAIN", "js": [["code": "window.pageSecret + 1"]]],
                context: nil, extensionID: extID, resources: nil,
                finish: { cont.resume(returning: $0) }, fail: { cont.resume(throwing: $0) }
            )
        }
        let mainList = try XCTUnwrap(mainResult as? [[String: Any]])
        XCTAssertEqual(mainList.first?["result"] as? Int, 43)

        // USER_SCRIPT world with messaging: true is isolated from pageSecret and exposes chrome.runtime.
        try ExtensionContentScripts.shared.configureWorld(["messaging": true], extensionID: extID)
        let usResult: Any? = try await withCheckedThrowingContinuation { cont in
            ExtensionContentScripts.shared.execute(
                in: ExtensionTargetPage(tab),
                details: [
                    "world": "USER_SCRIPT",
                    "js": [["code": "({ secret: typeof window.pageSecret, id: chrome.runtime.id, send: typeof chrome.runtime.sendMessage, connect: typeof chrome.runtime.connect })"]],
                ],
                context: nil, extensionID: extID, resources: nil,
                finish: { cont.resume(returning: $0) }, fail: { cont.resume(throwing: $0) }
            )
        }
        let usList = try XCTUnwrap(usResult as? [[String: Any]])
        let payload = try XCTUnwrap(usList.first?["result"] as? [String: Any])
        XCTAssertEqual(payload["secret"] as? String, "undefined")
        XCTAssertEqual(payload["id"] as? String, extID)
        XCTAssertEqual(payload["send"] as? String, "function")
        XCTAssertEqual(payload["connect"] as? String, "function")
    }

    // MARK: - browser.captivePortal

    func testCaptivePortalClassificationAndStateTransitions() {
        XCTAssertEqual(ExtensionCaptivePortal.classify(statusCode: 200, body: "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"), .clear)
        XCTAssertEqual(ExtensionCaptivePortal.classify(statusCode: 200, body: "<html>Sign in to Wi-Fi</html>"), .captive)
        XCTAssertEqual(ExtensionCaptivePortal.classify(statusCode: 302, body: nil), .captive)
        XCTAssertEqual(ExtensionCaptivePortal.classify(statusCode: 503, body: nil), .unreachable)

        let portal = ExtensionCaptivePortal(emitEvents: false)
        XCTAssertEqual(portal.state, .unknown)
        XCTAssertEqual(portal.getLastChecked(), 0)

        let first = portal.apply(probe: .clear)
        XCTAssertEqual(first.stateChanged, "not_captive")
        XCTAssertEqual(first.connectivity, "clear")

        let locked = portal.apply(probe: .captive)
        XCTAssertEqual(locked.stateChanged, "locked_portal")
        XCTAssertNil(locked.connectivity)

        let unlocked = portal.apply(probe: .clear)
        XCTAssertEqual(unlocked.stateChanged, "unlocked_portal")
        XCTAssertEqual(unlocked.connectivity, "captive")

        let offline = portal.apply(probe: .unreachable)
        XCTAssertEqual(offline.stateChanged, "unknown")
        XCTAssertNil(offline.connectivity)
    }

    // MARK: - Bookmarks dates & browsingData.removePasswords

    func testBookmarkDatesPersistAndUpdateOnChildChanges() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bm-dates-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let profile = UUID()
        let store = BookmarkStore(file: file)

        let folder = store.addFolder(named: "Reading", profile: profile)
        XCTAssertNotNil(folder.dateAdded)
        XCTAssertNotNil(folder.dateGroupModified)

        let item = store.add(url: URL(string: "https://swift.org")!, title: "Swift", profile: profile, into: folder.id)
        XCTAssertNotNil(item.dateAdded)
        store.saveNow(synchronously: true)

        let reloaded = BookmarkStore(file: file)
        let loadedFolder = reloaded.bookmark(withID: folder.id, profile: profile)
        XCTAssertNotNil(loadedFolder?.dateAdded)
        XCTAssertNotNil(loadedFolder?.dateGroupModified)
        XCTAssertNotNil(loadedFolder?.children.first?.dateAdded)
    }

    func testPasswordStoreRemoveByOriginsAndSince() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pw-rm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PasswordStore(folder: dir)
        store.save(origin: "https://a.example", username: "u1", password: "p1")
        store.save(origin: "https://b.example", username: "u2", password: "p2")
        store.save(origin: "https://c.example", username: "u3", password: "p3")

        // Exclude c.example and only match a.example.
        store.remove(origins: ["https://a.example"])
        XCTAssertEqual(store.logins.map(\.origin), ["https://b.example", "https://c.example"])

        // Exclude c.example removes b.example only.
        store.remove(excludeOrigins: ["https://c.example"])
        XCTAssertEqual(store.logins.map(\.origin), ["https://c.example"])

        // Future `since` removes nothing.
        store.remove(since: Date().addingTimeInterval(60))
        XCTAssertEqual(store.logins.count, 1)

        // Unfiltered removes everything remaining.
        store.remove()
        XCTAssertTrue(store.logins.isEmpty)
    }

    // MARK: - system.display.getDisplayLayout

    func testDisplayLayoutGeometry() {
        let primary = ExtensionSystem.DisplayRect(id: "1", left: 0, top: 0, width: 1440, height: 900)
        XCTAssertTrue(ExtensionSystem.displayLayout(for: [primary]).isEmpty)

        let right = ExtensionSystem.DisplayRect(id: "2", left: 1440, top: -180, width: 1920, height: 1080)
        let farRight = ExtensionSystem.DisplayRect(id: "3", left: 3360, top: 0, width: 1280, height: 720)
        let layout = ExtensionSystem.displayLayout(for: [primary, right, farRight])
        XCTAssertEqual(layout.count, 2)
        XCTAssertEqual(layout[0]["id"] as? String, "2")
        XCTAssertEqual(layout[0]["parentId"] as? String, "1")
        XCTAssertEqual(layout[0]["position"] as? String, "right")
        XCTAssertEqual(layout[0]["offset"] as? Int, -180)
        XCTAssertEqual(layout[1]["id"] as? String, "3")
        XCTAssertEqual(layout[1]["parentId"] as? String, "2")
        XCTAssertEqual(layout[1]["position"] as? String, "right")
        XCTAssertEqual(layout[1]["offset"] as? Int, 180)

        let above = ExtensionSystem.DisplayRect(id: "4", left: 100, top: -1080, width: 1920, height: 1080)
        let topLayout = ExtensionSystem.displayLayout(for: [primary, above])
        XCTAssertEqual(topLayout.first?["position"] as? String, "top")
        XCTAssertEqual(topLayout.first?["offset"] as? Int, 100)
    }

    // MARK: - declarativeContent PageStateMatcher css

    @MainActor
    func testDeclarativeContentCSSMatching() async throws {
        let rule: [String: Any] = [
            "conditions": [["pageUrl": ["hostEquals": "example.com"], "css": ["video", ".player"]]],
            "actions": [["instanceType": "declarativeContent.ShowAction"]],
        ]
        let url = URL(string: "https://example.com/watch")!
        XCTAssertFalse(ExtensionDeclarativeContent.matches(rule, url: url, matchedCSS: []))
        XCTAssertFalse(ExtensionDeclarativeContent.matches(rule, url: url, matchedCSS: ["video"]))
        XCTAssertTrue(ExtensionDeclarativeContent.matches(rule, url: url, matchedCSS: ["video", ".player"]))

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        webView.loadHTMLString("<!doctype html><html><body><div class='visible'>hi</div><div class='hidden' style='display:none'>no</div></body></html>", baseURL: url)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let text = try? await webView.evaluateJavaScript("document.querySelector('.visible')?.textContent") as? String, text == "hi" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let matched: Set<String> = await withCheckedContinuation { cont in
            ExtensionDeclarativeContent.checkCSS([".visible", ".hidden", ".missing"], in: webView) { cont.resume(returning: $0) }
        }
        XCTAssertTrue(matched.contains(".visible"))
        XCTAssertFalse(matched.contains(".hidden"))
        XCTAssertFalse(matched.contains(".missing"))
    }

    // MARK: - contextualIdentities.move & contentSettings.sound

    func testContextualIdentitiesReorder() {
        let a = Profile(name: "A", icon: "person.fill", usesSharedStore: true)
        let b = Profile(name: "B", icon: "briefcase.fill", usesSharedStore: false)
        let c = Profile(name: "C", icon: "cart.fill", usesSharedStore: false)
        var profiles = [a, b, c]

        ExtensionContainers.reorder(&profiles, moving: [c], to: 0)
        XCTAssertEqual(profiles.map(\.name), ["C", "A", "B"])

        ExtensionContainers.reorder(&profiles, moving: [c, a], to: -1)
        XCTAssertEqual(profiles.map(\.name), ["B", "C", "A"])
    }

    func testContentSettingsSoundSetAndClear() throws {
        let extID = "sound-test-\(UUID().uuidString)"
        let url = "https://noisy.example/video"
        defer { ExtensionContentSettings.shared.extensionRemoved(extID) }

        let before = try ExtensionContentSettings.shared.get(type: "sound", args: ["primaryUrl": url])
        XCTAssertEqual(before["setting"] as? String, "allow")

        try ExtensionContentSettings.shared.set(
            type: "sound",
            args: ["primaryPattern": "https://noisy.example/*", "setting": "block"],
            extensionID: extID
        )
        let blocked = try ExtensionContentSettings.shared.get(type: "sound", args: ["primaryUrl": url])
        XCTAssertEqual(blocked["setting"] as? String, "block")

        ExtensionContentSettings.shared.clear(type: "sound", extensionID: extID)
        let after = try ExtensionContentSettings.shared.get(type: "sound", args: ["primaryUrl": url])
        XCTAssertEqual(after["setting"] as? String, "allow")
    }

    // MARK: - chrome.webAuthenticationProxy

    @MainActor
    func testWebAuthenticationProxyEndToEnd() async throws {
        let proxy = ExtensionWebAuthn.shared
        let extA = "webauthn-a-\(UUID().uuidString)"
        let extB = "webauthn-b-\(UUID().uuidString)"
        var events: [(event: String, args: [Any], extID: String)] = []
        proxy.testEventSink = { event, args, extID in
            events.append((event, args, extID))
        }
        defer {
            proxy.testEventSink = nil
            proxy.extensionUnloaded(extA)
            proxy.extensionUnloaded(extB)
        }

        // Attach & exclusivity.
        try proxy.attach(extensionID: extA)
        XCTAssertThrowsError(try proxy.attach(extensionID: extA))
        XCTAssertThrowsError(try proxy.attach(extensionID: extB))
        XCTAssertThrowsError(try proxy.detach(extensionID: extB))

        let config = WKWebViewConfiguration()
        proxy.attach(config.userContentController)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        webView.loadHTMLString("<!doctype html><html><body>WebAuthn Test</body></html>", baseURL: URL(string: "https://auth.example/")!)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let active = try? await webView.evaluateJavaScript("window.__tuffWebAuthnActive") as? Bool, active { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        // 1. isUserVerifyingPlatformAuthenticatorAvailable
        let uvpaaTask = Task<Bool, Error> {
            try await webView.callAsyncJavaScript(
                "return await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable();",
                arguments: [:], in: nil, contentWorld: .page
            ) as? Bool ?? false
        }
        let uvpaaDeadline = Date().addingTimeInterval(5)
        while Date() < uvpaaDeadline && !events.contains(where: { $0.event == "webAuthenticationProxy.onIsUvpaaRequest" }) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let uvpaaEvent = try XCTUnwrap(events.first { $0.event == "webAuthenticationProxy.onIsUvpaaRequest" })
        let uvpaaID = try XCTUnwrap((uvpaaEvent.args.first as? [String: Any])?["requestId"] as? Int)
        try proxy.completeIsUvpaaRequest(["requestId": uvpaaID, "isUvpaa": true], extensionID: extA)
        let uvpaaResult = try await uvpaaTask.value
        XCTAssertTrue(uvpaaResult)

        // 2. navigator.credentials.create
        let createTask = Task<[String: Any], Error> {
            let val = try await webView.callAsyncJavaScript(
                """
                const cred = await navigator.credentials.create({
                  publicKey: {
                    challenge: new Uint8Array([1, 2, 3, 4]),
                    rp: { name: 'Example', id: 'auth.example' },
                    user: { id: new Uint8Array([9, 8]), name: 'alice', displayName: 'Alice' },
                    pubKeyCredParams: [{ type: 'public-key', alg: -7 }],
                  }
                });
                return {
                  id: cred.id,
                  type: cred.type,
                  rawLen: cred.rawId.byteLength,
                  clientDataLen: cred.response.clientDataJSON.byteLength,
                  transports: cred.response.getTransports(),
                };
                """,
                arguments: [:], in: nil, contentWorld: .page
            )
            return val as? [String: Any] ?? [:]
        }
        let createDeadline = Date().addingTimeInterval(5)
        while Date() < createDeadline && !events.contains(where: { $0.event == "webAuthenticationProxy.onCreateRequest" }) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let createEvent = try XCTUnwrap(events.first { $0.event == "webAuthenticationProxy.onCreateRequest" })
        let createPayload = try XCTUnwrap(createEvent.args.first as? [String: Any])
        let createID = try XCTUnwrap(createPayload["requestId"] as? Int)
        let reqJSON = try XCTUnwrap(createPayload["requestDetailsJson"] as? String)
        let reqObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reqJSON.utf8)) as? [String: Any])
        XCTAssertEqual(reqObj["challenge"] as? String, "AQIDBA")
        let responseJSON = #"{"id":"Y3JlZA","rawId":"Y3JlZA","type":"public-key","response":{"clientDataJSON":"e30","attestationObject":"AQID","transports":["internal"]}}"#
        try proxy.completeCreateRequest(["requestId": createID, "responseJson": responseJSON], extensionID: extA)
        let created = try await createTask.value
        XCTAssertEqual(created["id"] as? String, "Y3JlZA")
        XCTAssertEqual(created["type"] as? String, "public-key")
        XCTAssertEqual(created["rawLen"] as? Int, 4)
        XCTAssertEqual(created["clientDataLen"] as? Int, 2)
        XCTAssertEqual(created["transports"] as? [String], ["internal"])

        // 3. navigator.credentials.get + AbortSignal -> onRequestCanceled
        let abortTask = Task<String, Error> {
            let val = try await webView.callAsyncJavaScript(
                """
                const ac = new AbortController();
                setTimeout(() => ac.abort(), 80);
                try {
                  await navigator.credentials.get({
                    signal: ac.signal,
                    publicKey: { challenge: new Uint8Array([5, 6]) }
                  });
                  return 'resolved';
                } catch (e) {
                  return e.name;
                }
                """,
                arguments: [:], in: nil, contentWorld: .page
            )
            return val as? String ?? ""
        }
        let abortResult = try await abortTask.value
        XCTAssertEqual(abortResult, "AbortError")
        let cancelDeadline = Date().addingTimeInterval(2)
        while Date() < cancelDeadline && !events.contains(where: { $0.event == "webAuthenticationProxy.onRequestCanceled" }) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(events.contains { $0.event == "webAuthenticationProxy.onRequestCanceled" })

        try proxy.detach(extensionID: extA)
        XCTAssertNil(proxy.attachedExtensionID)
    }

    // MARK: - chrome.declarativeNetRequest

    func testDeclarativeNetRequestStaticCountAndMatchOutcome() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let staticRules: [[String: Any]] = [
            [
                "id": 10,
                "priority": 1,
                "action": ["type": "block"],
                "condition": ["urlFilter": "||ads.tracker.example^", "resourceTypes": ["script", "image"]],
            ],
            [
                "id": 11,
                "priority": 2,
                "action": ["type": "allow"],
                "condition": ["urlFilter": "||ads.tracker.example/safe.js", "resourceTypes": ["script"]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: staticRules).write(to: dir.appendingPathComponent("rules.json"))
        let manifest: [String: Any] = [
            "declarative_net_request": [
                "rule_resources": [
                    ["id": "ruleset_1", "enabled": true, "path": "rules.json"],
                ],
            ],
        ]

        XCTAssertEqual(
            ExtensionDNR.availableStaticRuleCount(manifest: manifest, resources: dir, enabledRulesetIDs: ["ruleset_1"]),
            ExtensionDNR.guaranteedMinimumStaticRules - 2
        )
        XCTAssertEqual(
            ExtensionDNR.availableStaticRuleCount(manifest: manifest, resources: dir, enabledRulesetIDs: []),
            ExtensionDNR.guaranteedMinimumStaticRules
        )

        // Block rule matches third-party script.
        let blocked = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://sub.ads.tracker.example/ad.js", "type": "script", "initiator": "https://news.example"],
            manifest: manifest, resources: dir, enabledRulesetIDs: ["ruleset_1"], dynamicRules: [], sessionRules: []
        )
        let blockedList = try XCTUnwrap(blocked["matchedRules"] as? [[String: Any]])
        XCTAssertEqual(blockedList.count, 1)
        XCTAssertEqual(blockedList[0]["ruleId"] as? Int, 10)
        XCTAssertEqual(blockedList[0]["rulesetId"] as? String, "ruleset_1")

        // Higher-priority allow rule wins over block rule.
        let allowed = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://ads.tracker.example/safe.js", "type": "script"],
            manifest: manifest, resources: dir, enabledRulesetIDs: ["ruleset_1"], dynamicRules: [], sessionRules: []
        )
        let allowedList = try XCTUnwrap(allowed["matchedRules"] as? [[String: Any]])
        XCTAssertEqual(allowedList.first?["ruleId"] as? Int, 11)

        // Dynamic rule with regexFilter & domainType thirdParty.
        let dynamicRules: [[String: Any]] = [
            [
                "id": 99,
                "priority": 5,
                "action": ["type": "block"],
                "condition": ["regexFilter": #"^https://pixel\.other\.example/t\d+"#, "domainType": "thirdParty"],
            ],
        ]
        let dynThird = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://pixel.other.example/t42", "type": "image", "initiator": "https://news.example"],
            manifest: manifest, resources: dir, enabledRulesetIDs: [], dynamicRules: dynamicRules, sessionRules: []
        )
        XCTAssertEqual((dynThird["matchedRules"] as? [[String: Any]])?.first?["rulesetId"] as? String, "_dynamic")

        let dynFirst = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://pixel.other.example/t42", "type": "image", "initiator": "https://www.other.example"],
            manifest: manifest, resources: dir, enabledRulesetIDs: [], dynamicRules: dynamicRules, sessionRules: []
        )
        XCTAssertTrue((dynFirst["matchedRules"] as? [[String: Any]])?.isEmpty == true)
    }

    // MARK: - tabs.moveInSuccession & cookies.getPartitionKey

    func testTabsMoveInSuccessionAlgorithm() {
        let a = Tab(url: URL(string: "https://a.example"))
        let b = Tab(url: URL(string: "https://b.example"))
        let c = Tab(url: URL(string: "https://c.example"))
        let d = Tab(url: URL(string: "https://d.example"))
        let all = [a, b, c, d]

        // Default: a -> b -> c
        ExtensionTabs.moveInSuccession(tabs: [a, b], target: c, allTabs: all, append: false, insert: false)
        XCTAssertTrue(a.successorTab === b)
        XCTAssertTrue(b.successorTab === c)
        XCTAssertNil(c.successorTab)

        // insert: true splices [d] before c, so b now points to d and d points to c.
        ExtensionTabs.moveInSuccession(tabs: [d], target: c, allTabs: all, append: false, insert: true)
        XCTAssertTrue(b.successorTab === d)
        XCTAssertTrue(d.successorTab === c)

        // append: true, insert: true splices [a] after d (inheriting d's old successor c).
        ExtensionTabs.moveInSuccession(tabs: [a], target: d, allTabs: all, append: true, insert: true)
        XCTAssertTrue(d.successorTab === a)
        XCTAssertTrue(a.successorTab === c)
    }

    func testCookiesGetPartitionKey() throws {
        let top = ExtensionCookies.partitionKey(for: URL(string: "https://sub.news.example.com/article"), frameID: 0)
        let key1 = try XCTUnwrap(top["partitionKey"] as? [String: Any])
        XCTAssertEqual(key1["topLevelSite"] as? String, "https://example.com")
        XCTAssertEqual(key1["hasCrossSiteAncestor"] as? Bool, false)

        let uk = ExtensionCookies.partitionKey(for: URL(string: "https://a.shop.co.uk/cart"), frameID: 3)
        let key2 = try XCTUnwrap(uk["partitionKey"] as? [String: Any])
        XCTAssertEqual(key2["topLevelSite"] as? String, "https://shop.co.uk")
        XCTAssertEqual(key2["hasCrossSiteAncestor"] as? Bool, true)

        let blank = ExtensionCookies.partitionKey(for: URL(string: "about:blank"), frameID: 0)
        let key3 = try XCTUnwrap(blank["partitionKey"] as? [String: Any])
        XCTAssertTrue(key3.isEmpty)
    }

    // MARK: - bookmarks.onChildrenReordered

    func testBookmarksChildrenReorderedDetection() {
        let a = Bookmark(title: "A", url: URL(string: "https://a.example"))
        let b = Bookmark(title: "B", url: URL(string: "https://b.example"))
        let c = Bookmark(title: "C", url: URL(string: "https://c.example"))
        let d = Bookmark(title: "D", url: URL(string: "https://d.example"))

        // Reversing 4 items displaces 3 items; bulk -> onChildrenReordered.
        let bulkReordered = ExtensionBookmarks.reorderedFolders(before: [a, b, c, d], after: [d, c, b, a], bulk: true)
        XCTAssertEqual(bulkReordered.count, 1)
        XCTAssertEqual(bulkReordered[0].parentID, ExtensionBookmarks.barID)
        XCTAssertEqual(bulkReordered[0].childIDs, [d, c, b, a].map(\.id.uuidString))

        // Non-bulk single move does not fire onChildrenReordered.
        let singleMove = ExtensionBookmarks.reorderedFolders(before: [a, b, c, d], after: [d, a, b, c], bulk: false)
        XCTAssertTrue(singleMove.isEmpty)
    }

    // MARK: - contentSettings images / cookies / automaticDownloads

    func testContentSettingsImagesCookiesAndAutomaticDownloads() throws {
        let extID = "cs-ext-\(UUID().uuidString)"
        let url = "https://media.example/page"
        defer { ExtensionContentSettings.shared.extensionRemoved(extID) }

        try ExtensionContentSettings.shared.set(
            type: "images",
            args: ["primaryPattern": "https://media.example/*", "setting": "block"],
            extensionID: extID
        )
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "images", args: ["primaryUrl": url])["setting"] as? String, "block")

        try ExtensionContentSettings.shared.set(
            type: "cookies",
            args: ["primaryPattern": "https://media.example/*", "setting": "block"],
            extensionID: extID
        )
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "cookies", args: ["primaryUrl": url])["setting"] as? String, "block")

        let rules = SiteSettings.shared.contentRulesJSON()
        XCTAssertTrue(rules.contains { ($0["action"] as? [String: Any])?["type"] as? String == "block" })
        XCTAssertTrue(rules.contains { ($0["action"] as? [String: Any])?["type"] as? String == "block-cookies" })

        try ExtensionContentSettings.shared.set(
            type: "cookies",
            args: ["primaryPattern": "https://media.example/*", "setting": "session_only"],
            extensionID: extID
        )
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "cookies", args: ["primaryUrl": url])["setting"] as? String, "session_only")

        try ExtensionContentSettings.shared.set(
            type: "automaticDownloads",
            args: ["primaryPattern": "https://media.example/*", "setting": "block"],
            extensionID: extID
        )
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "automaticDownloads", args: ["primaryUrl": url])["setting"] as? String, "block")

        ExtensionContentSettings.shared.extensionRemoved(extID)
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "images", args: ["primaryUrl": url])["setting"] as? String, "allow")
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "cookies", args: ["primaryUrl": url])["setting"] as? String, "allow")
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "automaticDownloads", args: ["primaryUrl": url])["setting"] as? String, "ask")
    }

    // MARK: - runtime.getPackageDirectoryEntry & menus.contexts

    func testPackageDirectoryEntryListingAndSandboxing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pkg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("icons"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try "{}".write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "shim".write(to: dir.appendingPathComponent("__tuff_compat.js"), atomically: true, encoding: .utf8)
        try "png".write(to: dir.appendingPathComponent("icons/icon.png"), atomically: true, encoding: .utf8)

        let entries = try ExtensionAPIBridge.packageList(path: "/", in: dir)
        let names = entries.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["icons", "manifest.json"])
        XCTAssertFalse(names.contains("__tuff_compat.js"))

        let stat = try ExtensionAPIBridge.packageStat(path: "/icons/icon.png", in: dir)
        XCTAssertEqual(stat["isFile"] as? Bool, true)
        XCTAssertEqual(stat["fullPath"] as? String, "/icons/icon.png")

        // Internal Tuff shim files are hidden.
        XCTAssertThrowsError(try ExtensionAPIBridge.packageStat(path: "/__tuff_compat.js", in: dir))
    }

    func testMenusContextsExtraction() {
        let menu = NSMenu()
        let openLink = NSMenuItem(title: "Open Link", action: nil, keyEquivalent: "")
        openLink.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenLink")
        menu.addItem(openLink)

        let capture = ExtensionMenus.CapturedTarget(
            timestamp: Date(), targetElementID: 12345, editable: false,
            linkURL: "https://example.com", linkText: "Example",
            srcURL: "https://example.com/a.png", mediaType: "image",
            selectionText: "hello", frameURL: "https://page.example/"
        )
        let contexts = ExtensionMenus.contexts(from: menu, capture: capture)
        XCTAssertTrue(contexts.contains("all"))
        XCTAssertTrue(contexts.contains("link"))
        XCTAssertTrue(contexts.contains("image"))
        XCTAssertTrue(contexts.contains("selection"))
        XCTAssertFalse(contexts.contains("editable"))
    }

    // MARK: - Bookmarks separators

    func testBookmarkSeparatorsPersistAndSkipSearchAndPages() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bm-sep-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let profile = UUID()
        let store = BookmarkStore(file: file)

        let folder = store.addFolder(named: "Links", profile: profile)
        let page = store.add(url: URL(string: "https://example.com")!, title: "Example", profile: profile, into: folder.id)
        let sep = store.addSeparator(profile: profile, into: folder.id, at: 1)

        XCTAssertTrue(sep.isSeparator)
        XCTAssertFalse(sep.isFolder)
        XCTAssertEqual(store.bookmark(withID: folder.id, profile: profile)?.children.count, 2)
        XCTAssertEqual(store.bookmark(withID: folder.id, profile: profile)?.pages.map(\.id), [page.id])
        XCTAssertEqual(store.search("Separator", limit: 10, profile: profile).count, 0)

        // Updating a separator is a no-op.
        store.update(sep.id, title: "Ignored", url: URL(string: "https://bad.example"), profile: profile)
        let updatedSep = try XCTUnwrap(store.bookmark(withID: sep.id, profile: profile))
        XCTAssertTrue(updatedSep.isSeparator)
        XCTAssertNil(updatedSep.url)

        // Persistence round-trip.
        store.saveNow(synchronously: true)
        let reloaded = BookmarkStore(file: file)
        let loadedSep = try XCTUnwrap(reloaded.bookmark(withID: sep.id, profile: profile))
        XCTAssertTrue(loadedSep.isSeparator)
        XCTAssertFalse(loadedSep.isFolder)

        // Sync maps it to a separator rather than a broken bookmark.
        var ids: [UUID: String] = [:]
        let tree = BookmarkMerge.localTree(reloaded.items(for: profile), base: [:], ids: &ids)
        let sepGUID = try XCTUnwrap(ids[sep.id])
        XCTAssertEqual(tree[sepGUID]?.kind, .separator)
    }

    // MARK: - tabs.setZoomSettings

    @MainActor
    func testTabZoomSettingsModesAndScopes() throws {
        let browser = BrowserState.makeIncognito()
        let tabA = browser.newTab(url: URL(string: "https://zoom-test.example/a"), select: true)
        let tabB = browser.newTab(url: URL(string: "https://zoom-test.example/b"), select: false)
        defer {
            tabA.tearDown()
            tabB.tearDown()
        }

        XCTAssertEqual(tabA.zoomMode, .automatic)
        XCTAssertEqual(tabA.zoomScope, .perOrigin)

        // Manual + per-origin is rejected per Chrome spec.
        XCTAssertThrowsError(try tabA.setZoomSettings(mode: "manual", scope: "per-origin"))
        XCTAssertThrowsError(try tabA.setZoomSettings(mode: "invalid", scope: nil))

        // Per-tab automatic zoom stays isolated from tabB.
        try tabA.setZoomSettings(mode: "automatic", scope: "per-tab")
        tabA.setZoom(1.5)
        XCTAssertEqual(Double(tabA.pageZoom), 1.5, accuracy: 0.001)
        XCTAssertEqual(Double(tabB.pageZoom), SiteZoom.defaultZoom, accuracy: 0.001)

        // Manual defaults to per-tab and preserves zoom across applySiteZoom().
        try tabA.setZoomSettings(mode: "manual", scope: nil)
        XCTAssertEqual(tabA.zoomScope, .perTab)
        tabA.setZoom(1.75)
        tabA.applySiteZoom()
        XCTAssertEqual(Double(tabA.pageZoom), 1.75, accuracy: 0.001)

        // Disabled resets to default and ignores subsequent zoom changes.
        try tabA.setZoomSettings(mode: "disabled", scope: "per-tab")
        XCTAssertEqual(Double(tabA.pageZoom), SiteZoom.defaultZoom, accuracy: 0.001)
        tabA.setZoom(2.0)
        XCTAssertEqual(Double(tabA.pageZoom), SiteZoom.defaultZoom, accuracy: 0.001)
    }

    // MARK: - declarativeNetRequest.updateStaticRules / getDisabledRuleIds

    func testDNRUpdateStaticRulesAndDisabledRuleIds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dnr-static-\(UUID().uuidString)", isDirectory: true)
        let stateFile = dir.appendingPathComponent("dnr-disabled.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rulesJSON = """
        [
          { "id": 1, "priority": 1, "action": { "type": "block" }, "condition": { "urlFilter": "||ads.example^" } },
          { "id": 2, "priority": 1, "action": { "type": "block" }, "condition": { "urlFilter": "||tracker.example^" } }
        ]
        """
        try rulesJSON.write(to: dir.appendingPathComponent("rules.json"), atomically: true, encoding: .utf8)
        let manifest: [String: Any] = [
            "declarative_net_request": [
                "rule_resources": [["id": "r1", "enabled": true, "path": "rules.json"]],
            ],
        ]

        let dnr = ExtensionDNR(file: stateFile)
        let extID = "ext-dnr-1"

        XCTAssertThrowsError(try dnr.disabledRuleIDs(rulesetID: "missing", extensionID: extID, manifest: manifest))
        XCTAssertEqual(try dnr.disabledRuleIDs(rulesetID: "r1", extensionID: extID, manifest: manifest), [])

        try dnr.updateStaticRules(rulesetID: "r1", disableRuleIDs: [1], enableRuleIDs: [], extensionID: extID, manifest: manifest, resources: dir)
        XCTAssertEqual(try dnr.disabledRuleIDs(rulesetID: "r1", extensionID: extID, manifest: manifest), [1])

        // Disabled rule 1 does not match; rule 2 still matches.
        let m1 = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://ads.example/banner.js", "type": "script"],
            manifest: manifest, resources: dir, enabledRulesetIDs: ["r1"], dynamicRules: [], sessionRules: [],
            disabledByRuleset: dnr.disabledMap(for: extID)
        )
        XCTAssertEqual((m1["matchedRules"] as? [[String: Any]])?.count, 0)

        let m2 = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://tracker.example/pixel.gif", "type": "image"],
            manifest: manifest, resources: dir, enabledRulesetIDs: ["r1"], dynamicRules: [], sessionRules: [],
            disabledByRuleset: dnr.disabledMap(for: extID)
        )
        XCTAssertEqual((m2["matchedRules"] as? [[String: Any]])?.first?["ruleId"] as? Int, 2)

        // Persistence round-trip and re-enable.
        let reloaded = ExtensionDNR(file: stateFile)
        XCTAssertEqual(try reloaded.disabledRuleIDs(rulesetID: "r1", extensionID: extID, manifest: manifest), [1])
        try reloaded.updateStaticRules(rulesetID: "r1", disableRuleIDs: [], enableRuleIDs: [1], extensionID: extID, manifest: manifest, resources: dir)
        XCTAssertEqual(try reloaded.disabledRuleIDs(rulesetID: "r1", extensionID: extID, manifest: manifest), [])

        let m1After = try ExtensionDNR.testMatchOutcome(
            request: ["url": "https://ads.example/banner.js", "type": "script"],
            manifest: manifest, resources: dir, enabledRulesetIDs: ["r1"], dynamicRules: [], sessionRules: [],
            disabledByRuleset: reloaded.disabledMap(for: extID)
        )
        XCTAssertEqual((m1After["matchedRules"] as? [[String: Any]])?.first?["ruleId"] as? Int, 1)
    }

    // MARK: - menus.overrideContext

    func testMenusOverrideContextValidationAndConsumption() throws {
        let menus = ExtensionMenus.shared
        let extID = "ext-menus-\(UUID().uuidString)"
        defer { menus.extensionUnloaded(extID) }

        XCTAssertThrowsError(try menus.overrideContext(["context": "bookmark"], extensionID: extID))
        XCTAssertThrowsError(try menus.overrideContext(["context": "tab"], extensionID: extID))
        XCTAssertThrowsError(try menus.overrideContext(["context": "invalid"], extensionID: extID))

        try menus.overrideContext(["context": "bookmark", "bookmarkId": "bm-123", "showDefaults": true], extensionID: extID)
        let consumed = try XCTUnwrap(menus.consumeOverride(for: extID))
        XCTAssertEqual(consumed.context, "bookmark")
        XCTAssertEqual(consumed.bookmarkID, "bm-123")
        XCTAssertTrue(consumed.showDefaults)
        XCTAssertNil(menus.consumeOverride(for: extID))

        menus.registerItem(["id": "open-custom", "title": "Custom Tab Action", "contexts": ["tab"]], extensionID: extID)
        XCTAssertTrue(menus.customItems(for: "tab").contains { $0.extensionID == extID && $0.items.first?.id == "open-custom" })
        menus.removeItem(id: "open-custom", extensionID: extID)
        XCTAssertFalse(menus.customItems(for: "tab").contains { $0.extensionID == extID })
    }

    // MARK: - storage.managed

    func testManagedStorageLoadingPrecedenceQueriesAndDiff() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-\(UUID().uuidString)", isDirectory: true)
        let dirA = root.appendingPathComponent("low", isDirectory: true)
        let dirB = root.appendingPathComponent("high", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let geckoManifest: [String: Any] = ["browser_specific_settings": ["gecko": ["id": "policy@example.org"]]]
        let lowPolicy = """
        { "name": "policy@example.org", "description": "Managed", "type": "storage", "data": { "theme": "dark", "limit": 10 } }
        """
        try lowPolicy.write(to: dirA.appendingPathComponent("policy@example.org.json"), atomically: true, encoding: .utf8)
        let highPolicy = """
        { "limit": 25, "extra": true }
        """
        try highPolicy.write(to: dirB.appendingPathComponent("ext-id-1.json"), atomically: true, encoding: .utf8)

        let savedRecords = ExtensionManager.shared.records
        // A policy file is named after the Gecko ID on the record of an AMO install.
        ExtensionManager.shared.records.append(ExtensionRecord(
            id: "ext-id-1", source: .firefox, storeID: "my-amo-addon", name: "Test",
            version: "1.0", enabled: true, path: nil, geckoID: "policy@example.org"
        ))
        defer { ExtensionManager.shared.records = savedRecords }

        let managed = ExtensionManagedStorage(directories: [dirA, dirB], readPreferences: false, emitEvents: false)

        let all = managed.get(keys: nil, extensionID: "ext-id-1", manifest: geckoManifest)
        XCTAssertEqual(all["theme"] as? String, "dark")
        XCTAssertEqual(all["limit"] as? Int, 25)
        XCTAssertEqual(all["extra"] as? Bool, true)

        XCTAssertEqual(managed.getKeys(extensionID: "ext-id-1", manifest: geckoManifest), ["extra", "limit", "theme"])
        let withDefaults = managed.get(keys: ["theme": "light", "missing": "fallback"], extensionID: "ext-id-1", manifest: geckoManifest)
        XCTAssertEqual(withDefaults["theme"] as? String, "dark")
        XCTAssertEqual(withDefaults["missing"] as? String, "fallback")
        XCTAssertGreaterThan(managed.getBytesInUse(keys: "theme", extensionID: "ext-id-1", manifest: geckoManifest), 0)

        // Change detection diff.
        managed.startMonitoring(extensionID: "ext-id-1", manifest: geckoManifest)
        try """
        { "limit": 99 }
        """.write(to: dirB.appendingPathComponent("ext-id-1.json"), atomically: true, encoding: .utf8)
        let emitted = managed.checkForChanges(manifests: ["ext-id-1": geckoManifest])
        let extDiff = try XCTUnwrap(emitted["ext-id-1"])
        XCTAssertEqual(extDiff["limit"]?["oldValue"] as? Int, 25)
        XCTAssertEqual(extDiff["limit"]?["newValue"] as? Int, 99)
        XCTAssertEqual(extDiff["extra"]?["oldValue"] as? Bool, true)
        XCTAssertNil(extDiff["extra"]?["newValue"])
        managed.stopMonitoring()
    }

    // MARK: - contentSettings.clipboard

    func testContentSettingsClipboardSetAndClear() throws {
        let extID = "ext-clip-\(UUID().uuidString)"
        let url = "https://clip.example/app"
        defer { ExtensionContentSettings.shared.extensionRemoved(extID) }

        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "clipboard", args: ["primaryUrl": url])["setting"] as? String, "ask")
        try ExtensionContentSettings.shared.set(
            type: "clipboard",
            args: ["primaryPattern": "https://clip.example/*", "setting": "block"],
            extensionID: extID
        )
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "clipboard", args: ["primaryUrl": url])["setting"] as? String, "block")

        ExtensionContentSettings.shared.clear(type: "clipboard", extensionID: extID)
        XCTAssertEqual(try ExtensionContentSettings.shared.get(type: "clipboard", args: ["primaryUrl": url])["setting"] as? String, "ask")
    }

    // MARK: - userScripts.onBeforeScript (Firefox)

    @MainActor
    func testFirefoxUserScriptsOnBeforeScriptAndDefineGlobals() async throws {
        let extID = "us-before-\(UUID().uuidString)"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("us-api-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            ExtensionContentScripts.shared.extensionUnloaded(extID)
            try? FileManager.default.removeItem(at: dir)
        }

        let apiJS = """
        browser.userScripts.onBeforeScript.addListener((script) => {
          script.defineGlobals({
            getGreeting: () => 'hello-' + (script.metadata && script.metadata.name),
          });
        });
        """
        try apiJS.write(to: dir.appendingPathComponent("api.js"), atomically: true, encoding: .utf8)

        let scripts = ExtensionContentScripts.shared
        scripts.extensionLoaded(extID, manifest: ["user_scripts": ["api_script": "api.js"]], resources: dir)
        _ = try scripts.register([
            "matches": ["https://example.com/*"],
            "runAt": "document_start",
            "scriptMetadata": ["name": "tuff"],
            "js": [["code": "window.__usBeforeResult = typeof getGreeting === 'function' ? getGreeting() : 'missing';"]],
        ], extensionID: extID, resources: dir, defaultWorld: "USER_SCRIPT")

        let config = WKWebViewConfiguration()
        scripts.attach(config.userContentController)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: config)
        webView.loadHTMLString("<!doctype html><html><body>hi</body></html>", baseURL: URL(string: "https://example.com/test")!)

        let world = scripts.userScriptWorld(extensionID: extID, worldID: nil)
        let deadline = Date().addingTimeInterval(5)
        var observed: String?
        while Date() < deadline {
            let value: String? = await withCheckedContinuation { cont in
                webView.evaluateJavaScript("window.__usBeforeResult || null", in: nil, in: world) { result in
                    if case .success(let val) = result {
                        cont.resume(returning: val as? String)
                    } else {
                        cont.resume(returning: nil)
                    }
                }
            }
            if let value {
                observed = value
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(observed, "hello-tuff")
    }

    // MARK: - browser.pkcs11

    func testPKCS11ManifestLifecycleAndRealCModuleABI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pkcs11-\(UUID().uuidString)", isDirectory: true)
        let manifestDir = root.appendingPathComponent("manifests", isDirectory: true)
        let stateFile = root.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Compile a minimal real PKCS#11 C dylib when clang is present so we test real dlopen + C_GetFunctionList.
        let dylibURL = root.appendingPathComponent("libmockpkcs11.dylib")
        var compiledRealDylib = false
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/clang") {
            let cFile = root.appendingPathComponent("mock.c")
            let cSource = """
            #include <stdint.h>
            #include <string.h>
            typedef unsigned long CK_RV;
            typedef unsigned long CK_ULONG;
            typedef unsigned long CK_SLOT_ID;
            typedef unsigned long CK_FLAGS;
            typedef unsigned char CK_BBOOL;
            typedef struct { uint8_t major; uint8_t minor; } CK_VERSION;
            typedef struct {
              uint8_t slotDescription[64];
              uint8_t manufacturerID[32];
              CK_FLAGS flags;
              CK_VERSION hardwareVersion;
              CK_VERSION firmwareVersion;
            } CK_SLOT_INFO;
            typedef struct {
              uint8_t label[32];
              uint8_t manufacturerID[32];
              uint8_t model[16];
              uint8_t serialNumber[16];
              CK_FLAGS flags;
              CK_ULONG ulMaxSessionCount, ulSessionCount, ulMaxRwSessionCount, ulRwSessionCount;
              CK_ULONG ulMaxPinLen, ulMinPinLen, ulTotalPublicMemory, ulFreePublicMemory;
              CK_ULONG ulTotalPrivateMemory, ulFreePrivateMemory;
              CK_VERSION hardwareVersion;
              CK_VERSION firmwareVersion;
              uint8_t utcTime[16];
            } CK_TOKEN_INFO;
            static CK_RV m_init(void *p) { return 0; }
            static CK_RV m_fin(void *p) { return 0; }
            static CK_RV m_slots(CK_BBOOL present, CK_SLOT_ID *list, CK_ULONG *count) {
              if (!list) { *count = 1; return 0; }
              list[0] = 7; *count = 1; return 0;
            }
            static CK_RV m_slotInfo(CK_SLOT_ID id, CK_SLOT_INFO *info) {
              memset(info, ' ', sizeof(*info));
              memcpy(info->slotDescription, "Tuff Virtual Reader", 19);
              info->flags = 1; /* CKF_TOKEN_PRESENT */
              return 0;
            }
            static CK_RV m_tokenInfo(CK_SLOT_ID id, CK_TOKEN_INFO *info) {
              memset(info, ' ', sizeof(*info));
              memcpy(info->label, "Tuff SmartCard", 14);
              memcpy(info->manufacturerID, "Tuff Labs", 9);
              memcpy(info->serialNumber, "SN123456", 8);
              info->flags = 8; /* CKF_USER_PIN_INITIALIZED */
              info->hardwareVersion.major = 2; info->hardwareVersion.minor = 1;
              info->firmwareVersion.major = 3; info->firmwareVersion.minor = 4;
              return 0;
            }
            typedef struct {
              CK_VERSION version;
              void *C_Initialize;
              void *C_Finalize;
              void *C_GetInfo;
              void *C_GetFunctionList;
              void *C_GetSlotList;
              void *C_GetSlotInfo;
              void *C_GetTokenInfo;
            } CK_FUNC_LIST;
            static CK_FUNC_LIST fnList = {
              {2, 40}, (void*)m_init, (void*)m_fin, 0, 0, (void*)m_slots, (void*)m_slotInfo, (void*)m_tokenInfo
            };
            CK_RV C_GetFunctionList(void **pp) { *pp = &fnList; return 0; }
            """
            try cSource.write(to: cFile, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
            proc.arguments = ["-shared", "-fPIC", cFile.path, "-o", dylibURL.path]
            try proc.run()
            proc.waitUntilExit()
            compiledRealDylib = proc.terminationStatus == 0
        }
        if !compiledRealDylib {
            try Data().write(to: dylibURL)
        }

        let manifestJSON = """
        {
          "name": "test_module",
          "description": "Test PKCS#11 Module",
          "path": "\(dylibURL.path)",
          "type": "pkcs11",
          "allowed_extensions": ["pkcs-ext@example.org"]
        }
        """
        try manifestJSON.write(to: manifestDir.appendingPathComponent("test_module.json"), atomically: true, encoding: .utf8)

        let extManifest: [String: Any] = ["browser_specific_settings": ["gecko": ["id": "pkcs-ext@example.org"]]]
        let savedRecords = ExtensionManager.shared.records
        ExtensionManager.shared.records.append(ExtensionRecord(
            id: "ext-1", source: .firefox, storeID: "pkcs-amo", name: "PKCS",
            version: "1.0", enabled: true, path: nil, geckoID: "pkcs-ext@example.org"
        ))
        defer { ExtensionManager.shared.records = savedRecords }
        let pkcs = ExtensionPKCS11(directories: [manifestDir], stateFile: stateFile)
        if !compiledRealDylib {
            pkcs.slotLoaderOverride = { _ in
                [ExtensionPKCS11.SlotInfo(
                    name: "Tuff Virtual Reader",
                    token: .init(name: "Tuff SmartCard", manufacturer: "Tuff Labs", hwVersion: "2.1", fwVersion: "3.4", serial: "SN123456", isLoggedIn: true)
                )]
            }
        }

        // Disallowed extension is rejected.
        XCTAssertThrowsError(try pkcs.isModuleInstalled(name: "test_module", extensionID: "other", manifest: nil))

        XCTAssertFalse(try pkcs.isModuleInstalled(name: "test_module", extensionID: "ext-1", manifest: extManifest))
        try pkcs.installModule(name: "test_module", flags: 0, extensionID: "ext-1", manifest: extManifest)
        XCTAssertTrue(try pkcs.isModuleInstalled(name: "test_module", extensionID: "ext-1", manifest: extManifest))

        let slots = try pkcs.getModuleSlots(name: "test_module", extensionID: "ext-1", manifest: extManifest)
        XCTAssertEqual(slots.count, 1)
        XCTAssertEqual(slots[0]["name"] as? String, "Tuff Virtual Reader")
        let token = try XCTUnwrap(slots[0]["token"] as? [String: Any])
        XCTAssertEqual(token["name"] as? String, "Tuff SmartCard")
        XCTAssertEqual(token["manufacturer"] as? String, "Tuff Labs")
        XCTAssertEqual(token["serial"] as? String, "SN123456")
        XCTAssertEqual(token["HWVersion"] as? String, "2.1")
        XCTAssertEqual(token["FWVersion"] as? String, "3.4")

        try pkcs.uninstallModule(name: "test_module", extensionID: "ext-1", manifest: extManifest)
        XCTAssertFalse(try pkcs.isModuleInstalled(name: "test_module", extensionID: "ext-1", manifest: extManifest))
    }

    // MARK: - proxy (PAC, direct, SOCKS4, auto_detect, onRequest)

    func testPACEvaluatorAndProxyPlanValidation() throws {
        let pac = try PACEvaluator(script: """
        function FindProxyForURL(url, host) {
          if (isPlainHostName(host) || dnsDomainIs(host, '.local')) return 'DIRECT';
          if (shExpMatch(url, 'https://corp.example/*')) return 'HTTPS corp-proxy.example:443; PROXY backup.example:8080; DIRECT';
          if (isInNet('10.1.2.3', '10.0.0.0', '255.0.0.0')) return 'SOCKS4 127.0.0.1:1080';
          return 'DIRECT';
        }
        """)

        XCTAssertEqual(try pac.evaluate(url: "http://intranet/", host: "intranet"), [.direct])
        XCTAssertEqual(
            try pac.evaluate(url: "https://corp.example/api", host: "corp.example"),
            [
                .http(host: "corp-proxy.example", port: 443, tls: true),
                .http(host: "backup.example", port: 8080, tls: false),
                .direct,
            ]
        )
        XCTAssertEqual(
            try pac.evaluate(url: "https://other.example/", host: "other.example"),
            [.socks4(host: "127.0.0.1", port: 1080)]
        )

        // Chrome direct, auto_detect, pac_script, socks4 plans validate cleanly.
        if case .relay(.direct) = try ExtensionProxyPlan.make(["mode": "direct"]) {} else { XCTFail("Expected direct relay") }
        if case .autoDetect = try ExtensionProxyPlan.make(["mode": "auto_detect"]) {} else { XCTFail("Expected autoDetect") }
        if case .relay(.pac) = try ExtensionProxyPlan.make([
            "mode": "pac_script",
            "pacScript": ["data": "function FindProxyForURL(u, h) { return 'DIRECT'; }"],
        ]) {} else { XCTFail("Expected PAC relay") }
        if case .relay(.staticRoutes(let routes, _)) = try ExtensionProxyPlan.make([
            "mode": "fixed_servers",
            "rules": ["singleProxy": ["scheme": "socks4", "host": "127.0.0.1", "port": 1080]],
        ]) {
            XCTAssertEqual(routes, [.socks4(host: "127.0.0.1", port: 1080)])
        } else {
            XCTFail("Expected SOCKS4 relay")
        }

        // Firefox ProxyInfo parsing.
        XCTAssertEqual(try ProxyRoute.fromFirefoxProxyInfo(["type": "direct"]), .direct)
        XCTAssertEqual(
            try ProxyRoute.fromFirefoxProxyInfo(["type": "socks", "host": "127.0.0.1", "port": 9050, "username": "u", "password": "p"]),
            .socks5(host: "127.0.0.1", port: 9050, username: "u", password: "p")
        )
        XCTAssertEqual(
            try ProxyRoute.fromFirefoxProxyInfo(["type": "socks4", "host": "127.0.0.1", "port": 1080]),
            .socks4(host: "127.0.0.1", port: 1080)
        )
    }

    func testExtensionProxyReachesIncognitoOnlyWhenAllowed() {
        let relay = ExtensionProxyRelay.shared
        let socks: [ProxyRoute] = [.socks4(host: "127.0.0.1", port: 1080)]
        relay.setMode(.staticRoutes(socks, bypassList: []))
        defer {
            relay.setMode(.none)
            relay.setIncognitoAccess(mode: false, extensionIDs: [])
        }
        func routes(isPrivate: Bool) -> [ProxyRoute] {
            var result: [ProxyRoute] = []
            relay.resolveRoutes(url: "https://example.com/", host: "example.com", method: "GET", isPrivate: isPrivate) { routes, _ in
                result = routes
            }
            return result
        }
        relay.setIncognitoAccess(mode: false, extensionIDs: [])
        XCTAssertEqual(routes(isPrivate: false), socks)
        XCTAssertEqual(routes(isPrivate: true), [.direct])
        XCTAssertFalse(relay.needsPrivateRelay)
        XCTAssertNil(relay.proxyConfiguration(isPrivate: true))

        relay.setIncognitoAccess(mode: true, extensionIDs: [])
        XCTAssertEqual(routes(isPrivate: true), socks)
        XCTAssertTrue(relay.needsPrivateRelay)

        // Chrome's scopes: Incognito ones need Incognito access, and Tuff keeps no separate values.
        XCTAssertNoThrow(try ExtensionSettings.checkScope(nil, allowedInIncognito: false))
        XCTAssertNoThrow(try ExtensionSettings.checkScope("regular", allowedInIncognito: false))
        XCTAssertNoThrow(try ExtensionSettings.checkScope("regular_only", allowedInIncognito: false))
        XCTAssertThrowsError(try ExtensionSettings.checkScope("incognito_persistent", allowedInIncognito: false)) {
            XCTAssertEqual($0.localizedDescription, "You do not have permission to access incognito preferences.")
        }
        XCTAssertThrowsError(try ExtensionSettings.checkScope("incognito_session_only", allowedInIncognito: true))
        XCTAssertThrowsError(try ExtensionSettings.checkScope("everywhere", allowedInIncognito: true))
    }

    // MARK: - theme.update (images & properties) and management.install hash verification

    func testThemeUpdateImagesPropertiesAndHashVerification() throws {
        let extID = "theme-ext-\(UUID().uuidString)"
        defer { ExtensionTheme.shared.reset(extensionID: extID) }

        // 1x1 transparent PNG data URL.
        let pngDataURL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
        try ExtensionTheme.shared.update([
            "colors": ["frame": "#224466"],
            "images": [
                "theme_frame": pngDataURL,
                "additional_backgrounds": [pngDataURL],
            ],
            "properties": [
                "additional_backgrounds_alignment": ["left top"],
                "additional_backgrounds_tiling": ["repeat"],
                "color_scheme": "dark",
            ],
        ], extensionID: extID)

        XCTAssertNotNil(ExtensionTheme.shared.tint)
        XCTAssertNotNil(ExtensionTheme.shared.headerImage)
        XCTAssertEqual(ExtensionTheme.shared.additionalLayers.count, 1)
        XCTAssertEqual(ExtensionTheme.shared.additionalLayers[0].alignment, "left top")
        XCTAssertEqual(ExtensionTheme.shared.additionalLayers[0].tiling, "repeat")
        XCTAssertEqual(ExtensionTheme.shared.colorScheme, "dark")

        ExtensionTheme.shared.reset(extensionID: extID)
        XCTAssertNil(ExtensionTheme.shared.tint)
        XCTAssertNil(ExtensionTheme.shared.headerImage)
        XCTAssertTrue(ExtensionTheme.shared.additionalLayers.isEmpty)

        // Hash verification for management.install.
        let sample = Data("tuff-theme".utf8)
        let sha256Hex = SHA256.hash(data: sample).map { String(format: "%02x", $0) }.joined()
        let sha512Hex = SHA512.hash(data: sample).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(ExtensionManager.verifyHash("sha256:\(sha256Hex)", of: sample))
        XCTAssertTrue(ExtensionManager.verifyHash("sha512:\(sha512Hex)", of: sample))
        XCTAssertFalse(ExtensionManager.verifyHash("sha256:0000000000000000000000000000000000000000000000000000000000000000", of: sample))
        XCTAssertFalse(ExtensionManager.verifyHash("md5:1234", of: sample))
    }

    // MARK: - External messaging (onConnectExternal, inter-extension onMessageExternal, onRequestExternal)

    func testExternalMessagingInterExtensionPoliciesAndPortLifecycle() {
        let ext = ExtensionExternalMessaging.shared
        let targetDefault = "ext-target-default-\(UUID().uuidString)"
        let targetRestricted = "ext-target-restricted-\(UUID().uuidString)"
        let targetWildcard = "ext-target-wildcard-\(UUID().uuidString)"
        let targetMatchesOnly = "ext-target-matches-only-\(UUID().uuidString)"
        let senderA = "ext-sender-a-\(UUID().uuidString)"
        let senderB = "ext-sender-b-\(UUID().uuidString)"
        defer {
            ext.extensionUnloaded(targetDefault)
            ext.extensionUnloaded(targetRestricted)
            ext.extensionUnloaded(targetWildcard)
            ext.extensionUnloaded(targetMatchesOnly)
            ext.extensionUnloaded(senderA)
            ext.extensionUnloaded(senderB)
        }

        // Omitting externally_connectable allows all other extensions (Chrome default), not self.
        ext.extensionLoaded(targetDefault, manifest: ["manifest_version": 3])
        XCTAssertTrue(ext.allowsExtension(senderID: senderA, targetID: targetDefault))
        XCTAssertFalse(ext.allowsExtension(senderID: targetDefault, targetID: targetDefault))

        // Explicit ids allow only listed extensions.
        ext.extensionLoaded(targetRestricted, manifest: ["externally_connectable": ["ids": [senderA]]])
        XCTAssertTrue(ext.allowsExtension(senderID: senderA, targetID: targetRestricted))
        XCTAssertFalse(ext.allowsExtension(senderID: senderB, targetID: targetRestricted))

        // Wildcard id allows any other extension.
        ext.extensionLoaded(targetWildcard, manifest: ["externally_connectable": ["ids": ["*"]]])
        XCTAssertTrue(ext.allowsExtension(senderID: senderB, targetID: targetWildcard))

        // Manifest with externally_connectable.matches only (no ids) disallows other extensions.
        ext.extensionLoaded(targetMatchesOnly, manifest: ["externally_connectable": ["matches": ["https://example.com/*"]]])
        XCTAssertFalse(ext.allowsExtension(senderID: senderA, targetID: targetMatchesOnly))

        // Port lifecycle and cleanup on disconnect / unload.
        let p1 = "port-1-\(UUID().uuidString)"
        let p2 = "port-2-\(UUID().uuidString)"
        ext.registerPortForTesting(portID: p1, targetID: targetRestricted, senderID: senderA)
        ext.registerPortForTesting(portID: p2, targetID: targetRestricted, senderID: senderA)
        XCTAssertEqual(ext.openPortCount(for: targetRestricted), 2)

        ext.clientPortDisconnect(portID: p1, senderID: senderA)
        XCTAssertEqual(ext.openPortCount(for: targetRestricted), 1)

        // Wrong extension cannot disconnect another extension's port.
        ext.targetPortDisconnect(portID: p2, extensionID: senderB)
        XCTAssertEqual(ext.openPortCount(for: targetRestricted), 1)

        // Unloading the sender cleans up remaining ports to the target.
        ext.extensionUnloaded(senderA)
        XCTAssertEqual(ext.openPortCount(for: targetRestricted), 0)
    }

    // MARK: - webRequest.getSecurityInfo

    /// A self-signed P-256 certificate made for this test ("CN=Tuff Test Root, O=Tuff Tests",
    /// valid to 2126). Reading the system's anchors instead hits the trust store on the main
    /// thread, which the Security framework warns about once per certificate.
    private static let testCertificateDER = Data(base64Encoded: """
        MIICQjCCAegCCQCslZn8A3PMnTAKBggqhkjOPQQDAjAuMRcwFQYDVQQDDA5UdWZmIFRlc3QgUm9v
        dDETMBEGA1UECgwKVHVmZiBUZXN0czAgFw0yNjEyMTgyMDExMzlaGA8yMTI2MTEyNDIwMTEzOVow
        LjEXMBUGA1UEAwwOVHVmZiBUZXN0IFJvb3QxEzARBgNVBAoMClR1ZmYgVGVzdHMwggFLMIIBAwYH
        KoZIzj0CATCB9wIBATAsBgcqhkjOPQEBAiEA/////wAAAAEAAAAAAAAAAAAAAAD/////////////
        //8wWwQg/////wAAAAEAAAAAAAAAAAAAAAD///////////////wEIFrGNdiqOpPns+u9VXaYhrxl
        HQawzFOw9jvOPD4n0mBLAxUAxJ02CIbnBJNqZnjhE50mt4GffpAEQQRrF9Hy4SxCR/i85uVjpEDy
        dwN9gS3rM6D0oTlF2JjClk/jQuL+Gn+bjufrSnwPnhYrzjNXazFezsu2QGg3v1H1AiEA/////wAA
        AAD//////////7zm+q2nF56E87nKwvxjJVECAQEDQgAE0tZZ7pLegRb8cesxG60jbFSukDtfE28o
        vhH+0DDrYch5I/sIoktoURM6vl9HHEeJJmXVyociyZpcFETdDT2psDAKBggqhkjOPQQDAgNIADBF
        AiAErSIR1MJzJ/0His+8viCR0XQq1ME/4bCMRb5fdGEENQIhAI2utREiWXWh+NXjGu4NWl94b0ac
        Y2Kjgs/8al4sVs7q
        """, options: .ignoreUnknownCharacters)!

    func testWebRequestGetSecurityInfoHTTPAndSecCertificateExtraction() throws {
        let sec = ExtensionSecurityInfo.shared

        // Plain HTTP returns insecure with empty certificates.
        var httpInfo: [String: Any] = [:]
        sec.securityInfo(for: URL(string: "http://example.com/"), tab: nil, options: [:]) { httpInfo = $0 }
        XCTAssertEqual(httpInfo["state"] as? String, "insecure")
        XCTAssertEqual((httpInfo["certificates"] as? [[String: Any]])?.count, 0)

        let sampleCert = try XCTUnwrap(SecCertificateCreateWithData(nil, Self.testCertificateDER as CFData))

        let certInfo = ExtensionSecurityInfo.certificateInfo(from: sampleCert, isBuiltInRoot: true, includeRawDER: true)
        XCTAssertTrue((certInfo["subject"] as? String ?? "").contains("Tuff Test Root"))
        XCTAssertFalse((certInfo["issuer"] as? String ?? "").isEmpty)
        let fp = try XCTUnwrap(certInfo["fingerprint"] as? [String: String])
        XCTAssertEqual(fp["sha256"]?.split(separator: ":").count, 32)
        XCTAssertEqual(fp["sha1"]?.split(separator: ":").count, 20)
        let spki = try XCTUnwrap(certInfo["subjectPublicKeyInfoDigest"] as? [String: String])
        XCTAssertFalse((spki["sha256"] ?? "").isEmpty)
        let validity = try XCTUnwrap(certInfo["validity"] as? [String: Int64])
        XCTAssertGreaterThan(validity["end"] ?? 0, validity["start"] ?? 0)
        XCTAssertEqual(certInfo["isBuiltInRoot"] as? Bool, true)
        let rawDER = try XCTUnwrap(certInfo["rawDER"] as? [Int])
        XCTAssertEqual(rawDER.count, Self.testCertificateDER.count)

        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([sampleCert] as CFArray, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let unwrappedTrust = try XCTUnwrap(trust)
        // Reading an unevaluated trust evaluates it, which blocks: as in the app, off the main thread.
        let done = expectation(description: "security info")
        var info: [String: Any] = [:]
        DispatchQueue.global(qos: .userInitiated).async {
            info = ExtensionSecurityInfo.securityInfo(from: unwrappedTrust, includeChain: true, includeRawDER: false)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(info["protocolVersion"] as? String, "TLSv1.3")
        // Nothing vouches for a self-signed certificate the Mac has never seen.
        XCTAssertEqual(info["isUntrusted"] as? Bool, true)
        let certs = try XCTUnwrap(info["certificates"] as? [[String: Any]])
        XCTAssertEqual(certs.count, 1)
        XCTAssertNil(certs[0]["rawDER"])
    }

    // MARK: - declarativeNetRequest.onRuleMatchedDebug

    func testDNRDebugResourceTypeMappingAndPermissionGating() {
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 3, isMainFrame: true), "main_frame")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 3, isMainFrame: false), "sub_frame")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 4, isMainFrame: false), "image")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 10, isMainFrame: false), "script")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 11, isMainFrame: false), "stylesheet")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 5, isMainFrame: false), "xmlhttprequest")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 12, isMainFrame: false), "xmlhttprequest")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 6, isMainFrame: false), "font")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 7, isMainFrame: false), "media")
        XCTAssertEqual(ExtensionDNR.dnrResourceType(rawType: 99, isMainFrame: false), "other")

        XCTAssertEqual(ExtensionAPIPermissions.event(ExtensionDNR.debugEvent), "declarativeNetRequestFeedback")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "tabCapture", method: "capture"), "tabCapture")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "desktopCapture", method: "chooseDesktopMedia"), "desktopCapture")
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "webRequest", method: "getSecurityInfo"), "webRequest")

        let extID = "dnr-debug-\(UUID().uuidString)"
        ExtensionDNR.shared.syncDebugRules(
            extensionID: extID,
            enabledRulesetIDs: ["r1"],
            dynamicRules: [["id": 1, "action": ["type": "block"], "condition": ["urlFilter": "||ads.example"]]],
            sessionRules: []
        )
        ExtensionDNR.shared.extensionUnloaded(extID)
    }

    // MARK: - tabCapture & desktopCapture

    @MainActor
    func testTabCaptureLifecycleAndDesktopSourceEnumeration() throws {
        let capture = ExtensionCapture.shared
        let extID = "cap-ext-\(UUID().uuidString)"
        let otherExt = "cap-other-\(UUID().uuidString)"
        let tab = Tab(url: URL(string: "https://example.com/")!)
        let tabs = [tab]
        defer {
            capture.extensionUnloaded(extID)
            capture.extensionUnloaded(otherExt)
        }

        // Constraint parsing clamps bounds cleanly.
        let parsed = ExtensionCapture.parseConstraints([
            "videoConstraints": ["mandatory": ["maxWidth": 800, "maxHeight": 600, "maxFrameRate": 24]],
        ])
        XCTAssertEqual(parsed.width, 800)
        XCTAssertEqual(parsed.height, 600)
        XCTAssertEqual(parsed.fps, 24)

        // Mint stream ID and verify single-use & ownership enforcement.
        let streamID = capture.mintTabStreamID(targetTab: tab, consumerTab: nil, extensionID: extID)
        XCTAssertTrue(streamID.hasPrefix("tuff-tab-"))
        XCTAssertThrowsError(try capture.startStreamCapture(streamID: streamID, constraints: [:], extensionID: otherExt))

        // Valid mint + startStreamCapture tracks active capture.
        let streamID2 = capture.mintTabStreamID(targetTab: tab, consumerTab: nil, extensionID: extID)
        let started = try capture.startStreamCapture(streamID: streamID2, constraints: [:], extensionID: extID)
        let captureID = try XCTUnwrap(started["captureId"] as? String)
        // Token cannot be reused.
        XCTAssertThrowsError(try capture.startStreamCapture(streamID: streamID2, constraints: [:], extensionID: extID))

        let activeTabs = capture.capturedTabs(for: extID, in: tabs)
        XCTAssertEqual(activeTabs.count, 1)
        XCTAssertEqual(activeTabs[0]["tabIndex"] as? Int, 0)
        XCTAssertEqual(activeTabs[0]["status"] as? String, "active")

        capture.stopCapture(captureID: captureID, extensionID: extID)
        XCTAssertTrue(capture.capturedTabs(for: extID, in: tabs).isEmpty)

        // startActiveTabCapture + tabClosed clears active sessions.
        let activeInfo = capture.startActiveTabCapture(tab: tab, options: [:], extensionID: extID)
        XCTAssertNotNil(activeInfo["captureId"] as? String)
        XCTAssertEqual(capture.capturedTabs(for: extID, in: tabs).count, 1)
        capture.tabClosed(tab)
        XCTAssertTrue(capture.capturedTabs(for: extID, in: tabs).isEmpty)

        // desktopCapture source enumeration includes our tab.
        let tabSources = ExtensionCapture.enumerateDesktopSources(["tab"], tabs: tabs)
        XCTAssertTrue(tabSources.contains { $0.choice.id == "tab:\(tab.id.uuidString)" })
    }

    @MainActor
    func testCaptureAndFindRefuseInternalAndOtherExtensionPagesAndUninvokedTabs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("capture-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try #"{"manifest_version":3,"name":"Capture check","version":"1.0","permissions":["tabCapture"]}"#
            .write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let context = WKWebExtensionContext(for: try await WKWebExtension(resourceBaseURL: directory))

        XCTAssertTrue(ExtensionFind.isOffLimits(URL(string: "tuff://history"), for: context))
        XCTAssertTrue(ExtensionFind.isOffLimits(URL(string: "chrome-extension://abcdefghijklmnopabcdefghijklmnop/page.html"), for: context))
        XCTAssertFalse(ExtensionFind.isOffLimits(URL(string: "https://example.com/"), for: context))
        XCTAssertFalse(ExtensionFind.isOffLimits(nil, for: context))

        // A tab the extension wasn't invoked on can't be captured.
        let tab = Tab(url: URL(string: "https://example.com/")!)
        XCTAssertThrowsError(try ExtensionCapture.checkTabCapture(tab, context: context))
    }

    // MARK: - contentSettings.autoVerify.set

    func testContentSettingsAutoVerifyPerSiteAndGlobal() throws {
        let cs = ExtensionContentSettings.shared
        let extID = "av-ext-\(UUID().uuidString)"
        let url = "https://autoverify.example/page"
        defer { cs.extensionRemoved(extID) }

        // Default is allow.
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": url])["setting"] as? String, "allow")

        // Per-site block.
        try cs.set(type: "autoVerify", args: ["primaryPattern": "https://autoverify.example/*", "setting": "block"], extensionID: extID)
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": url])["setting"] as? String, "block")
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": "https://other.example/"])["setting"] as? String, "allow")

        // Clear restores default.
        cs.clear(type: "autoVerify", extensionID: extID)
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": url])["setting"] as? String, "allow")

        // Global block + undo on extensionRemoved.
        try cs.set(type: "autoVerify", args: ["primaryPattern": "<all_urls>", "setting": "block"], extensionID: extID)
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": "https://other.example/"])["setting"] as? String, "block")

        // Invalid setting rejected.
        XCTAssertThrowsError(try cs.set(type: "autoVerify", args: ["primaryPattern": "<all_urls>", "setting": "ask"], extensionID: extID))

        cs.extensionRemoved(extID)
        XCTAssertEqual(try cs.get(type: "autoVerify", args: ["primaryUrl": "https://other.example/"])["setting"] as? String, "allow")
    }

    // MARK: - runtime.onSuspend & runtime.onSuspendCanceled

    func testRuntimeSuspendLifecycleHelpers() {
        let extID = "suspend-ext-\(UUID().uuidString)"
        // Calling beginSuspend and cancelSuspend is idempotent and safe without active contexts.
        ExtensionManager.shared.beginSuspend(id: extID)
        ExtensionManager.shared.beginSuspend(id: extID)
        ExtensionManager.shared.cancelSuspend(id: extID)
        ExtensionManager.shared.cancelSuspend(id: extID)
    }

    // MARK: - Compat shim JavaScript syntax & bootstrap verification

    func testCompatShimParsesAndInitializesInJavaScriptCore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-compat-js-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try #"{"manifest_version":3,"name":"Test","version":"1.0"}"#.write(
            to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8
        )
        ExtensionCompat.patch(extensionAt: dir)
        let shimSource = try String(contentsOf: dir.appendingPathComponent(ExtensionCompat.shimName), encoding: .utf8)

        let ctx = try XCTUnwrap(JSContext())
        var jsError: String?
        ctx.exceptionHandler = { _, exc in jsError = exc?.toString() }
        // Provide a minimal privileged extension-page global so the entire shim executes cleanly.
        ctx.evaluateScript("""
        var location = { protocol: 'chrome-extension:', href: 'chrome-extension://ext-self/bg.html' };
        var chrome = {
          runtime: {
            id: 'ext-self',
            getManifest: function () { return { permissions: ['tabCapture', 'desktopCapture', 'webRequest', 'declarativeNetRequest', 'declarativeNetRequestFeedback'] }; },
            sendMessage: function () { return Promise.resolve(); },
            connect: function () { return { name: '', postMessage: function () {}, disconnect: function () {}, onMessage: { addListener: function () {} }, onDisconnect: { addListener: function () {} } }; },
            onMessage: { addListener: function () {}, removeListener: function () {}, hasListener: function () { return false; } },
            onInstalled: { addListener: function () {}, removeListener: function () {}, hasListener: function () { return false; } }
          },
          tabs: {
            create: function () { return Promise.reject(new Error('__tuff_api__:{"value":null}')); },
            query: function () { return Promise.resolve([]); },
            get: function () { return Promise.resolve({ id: 1, index: 0 }); }
          },
          windows: { getLastFocused: function () { return Promise.resolve({ id: 1 }); } },
          webRequest: {
            onBeforeRequest: { addListener: function () {}, removeListener: function () {}, hasListener: function () { return false; } },
            onAuthRequired: { addListener: function () {}, removeListener: function () {}, hasListener: function () { return false; } }
          },
          declarativeNetRequest: { getEnabledRulesets: function () { return Promise.resolve([]); } },
          devtools: {
            inspectedWindow: { tabId: 1, eval: function (expr, cb) { if (cb) cb(false); } },
            network: {},
            panels: { create: function (t, i, p, cb) { if (cb) cb({}); } }
          }
        };
        """)
        XCTAssertNil(jsError, "Setup failed: \(jsError ?? "")")

        ctx.evaluateScript(shimSource)
        XCTAssertNil(jsError, "Compat shim threw: \(jsError ?? "")")

        // Verify all newly wired APIs exist on `chrome`.
        let check = ctx.evaluateScript("""
        ({
          tabCapture: typeof chrome.tabCapture.capture === 'function'
            && typeof chrome.tabCapture.getCapturedTabs === 'function'
            && typeof chrome.tabCapture.getMediaStreamId === 'function'
            && typeof chrome.tabCapture.onStatusChanged.addListener === 'function',
          desktopCapture: typeof chrome.desktopCapture.chooseDesktopMedia === 'function'
            && typeof chrome.desktopCapture.cancelChooseDesktopMedia === 'function',
          securityInfo: typeof chrome.webRequest.getSecurityInfo === 'function',
          dnrDebug: typeof chrome.declarativeNetRequest.onRuleMatchedDebug.addListener === 'function',
          suspend: typeof chrome.runtime.onSuspend.addListener === 'function'
            && typeof chrome.runtime.onSuspendCanceled.addListener === 'function',
          connectExternal: typeof chrome.runtime.onConnectExternal.addListener === 'function',
          requestExternal: typeof chrome.extension.onRequestExternal.addListener === 'function',
          identity: typeof chrome.identity.getAuthToken === 'function'
            && typeof chrome.identity.removeCachedAuthToken === 'function'
            && typeof chrome.identity.clearAllCachedAuthTokens === 'function'
            && typeof chrome.identity.getProfileUserInfo === 'function'
            && typeof chrome.identity.getAccounts === 'function'
            && typeof chrome.identity.onSignInChanged.addListener === 'function',
          devtools: typeof chrome.devtools.inspectedWindow.getResources === 'function'
            && typeof chrome.devtools.inspectedWindow.onResourceAdded.addListener === 'function'
            && typeof chrome.devtools.inspectedWindow.onResourceContentCommitted.addListener === 'function'
            && typeof chrome.devtools.network.getHAR === 'function'
            && typeof chrome.devtools.network.onRequestFinished.addListener === 'function'
            && typeof chrome.devtools.panels.setOpenResourceHandler === 'function'
            && typeof chrome.devtools.panels.openResource === 'function'
            && typeof chrome.devtools.panels.elements.createSidebarPane === 'function'
            && typeof chrome.devtools.panels.elements.onSelectionChanged.addListener === 'function'
            && typeof chrome.devtools.panels.sources.createSidebarPane === 'function'
        })
        """)?.toDictionary() as? [String: Bool]
        XCTAssertNil(jsError, "Verification threw: \(jsError ?? "")")
        XCTAssertEqual(check?["tabCapture"], true)
        XCTAssertEqual(check?["desktopCapture"], true)
        XCTAssertEqual(check?["securityInfo"], true)
        XCTAssertEqual(check?["dnrDebug"], true)
        XCTAssertEqual(check?["suspend"], true)
        XCTAssertEqual(check?["connectExternal"], true)
        XCTAssertEqual(check?["requestExternal"], true)
        XCTAssertEqual(check?["identity"], true)
        XCTAssertEqual(check?["devtools"], true)
    }

    // MARK: - webRequest.onAuthRequired blocking

    @MainActor
    func testWebRequestBlockingAuthRequiredCredentialsCancelAndFiltering() async {
        let blocking = ExtensionWebRequestBlocking.shared
        let extA = "auth-ext-a-\(UUID().uuidString)"
        let extB = "auth-ext-b-\(UUID().uuidString)"
        defer {
            blocking.authResolverOverride = nil
            blocking.extensionUnloaded(extA)
            blocking.extensionUnloaded(extB)
        }

        blocking.registerAuth(extensionID: extA, urls: ["https://auth.example/*"], types: ["main_frame"])
        blocking.registerAuth(extensionID: extB, urls: ["https://cancel.example/*"], types: nil)
        XCTAssertTrue(blocking.hasAuthListeners)

        blocking.authResolverOverride = { extID, details in
            if extID == extA, (details["scheme"] as? String) == "basic" {
                return ["authCredentials": ["username": "alice", "password": "secret"]]
            }
            if extID == extB {
                return ["cancel": true]
            }
            return nil
        }

        let credDecision = await blocking.resolveAuthChallenge(
            url: URL(string: "https://auth.example/admin")!,
            host: "auth.example", port: 443, realm: "Admin", scheme: "basic", tab: nil
        )
        XCTAssertEqual(credDecision, .credentials(username: "alice", password: "secret"))

        let cancelDecision = await blocking.resolveAuthChallenge(
            url: URL(string: "https://cancel.example/private")!,
            host: "cancel.example", port: 443, realm: nil, scheme: "digest", tab: nil
        )
        XCTAssertEqual(cancelDecision, .cancel)

        let unmatched = await blocking.resolveAuthChallenge(
            url: URL(string: "https://other.example/")!,
            host: "other.example", port: 443, realm: nil, scheme: "basic", tab: nil
        )
        XCTAssertEqual(unmatched, .none)

        blocking.extensionUnloaded(extA)
        blocking.extensionUnloaded(extB)
        XCTAssertFalse(blocking.hasAuthListeners)
    }

    // MARK: - chrome.identity (getAuthToken, cache, accounts, profileUserInfo)

    func testIdentityAuthTokenCacheFragmentParsingAndAccounts() throws {
        let identity = ExtensionIdentity.shared
        let extID = "id-ext-\(UUID().uuidString)"
        defer { identity.extensionUnloaded(extID) }

        // OAuth URL & fragment parsing.
        let oauthURL = try XCTUnwrap(ExtensionIdentity.googleOAuthURL(
            clientID: "cid-123.apps.googleusercontent.com",
            extensionID: extID,
            scopes: ["openid", "email"],
            state: "st8"
        ))
        XCTAssertTrue(oauthURL.absoluteString.contains("state=st8"))
        XCTAssertTrue(oauthURL.absoluteString.contains("client_id=cid-123.apps.googleusercontent.com"))
        XCTAssertTrue(oauthURL.absoluteString.contains("response_type=token"))
        XCTAssertTrue(oauthURL.absoluteString.contains("\(extID).chromiumapp.org"))

        let redirect = URL(string: "https://\(extID).chromiumapp.org/#access_token=tok_abc&expires_in=3600&scope=openid%20email&state=st8")!
        let parsed = try XCTUnwrap(ExtensionIdentity.parseOAuthFragment(url: redirect))
        XCTAssertEqual(parsed.state, "st8")
        XCTAssertEqual(ExtensionIdentity.randomState().count, 43)
        XCTAssertNotEqual(ExtensionIdentity.randomState(), ExtensionIdentity.randomState())

        // Only the exact HTTPS callback completes a flow.
        let host = "\(extID).chromiumapp.org"
        XCTAssertTrue(ExtensionIdentity.isCallback(redirect, host: host, path: "/"))
        XCTAssertTrue(ExtensionIdentity.isCallback(URL(string: "https://\(host)/cb?code=1")!, host: host, path: nil))
        XCTAssertFalse(ExtensionIdentity.isCallback(URL(string: "https://\(host)/cb")!, host: host, path: "/"))
        XCTAssertFalse(ExtensionIdentity.isCallback(URL(string: "http://\(host)/")!, host: host, path: nil))
        XCTAssertFalse(ExtensionIdentity.isCallback(URL(string: "https://\(host):8443/")!, host: host, path: nil))
        XCTAssertFalse(ExtensionIdentity.isCallback(URL(string: "https://a:b@\(host)/")!, host: host, path: nil))
        XCTAssertFalse(ExtensionIdentity.isCallback(URL(string: "https://evil.com/?\(host)")!, host: host, path: nil))
        XCTAssertEqual(parsed.token, "tok_abc")
        XCTAssertEqual(parsed.expiresIn, 3600)
        XCTAssertEqual(parsed.scopes, ["openid", "email"])

        // Non-interactive getAuthToken fails when nothing is cached.
        let manifest: [String: Any] = ["oauth2": ["client_id": "cid-123", "scopes": ["openid", "email"]]]
        let missExp = expectation(description: "non-interactive miss")
        identity.getAuthToken(details: ["interactive": false], manifest: manifest, extensionID: extID, finish: { _ in
            XCTFail("Expected miss")
            missExp.fulfill()
        }, fail: { error in
            XCTAssertTrue(error.localizedDescription.contains("OAuth2 not granted"))
            missExp.fulfill()
        })
        wait(for: [missExp], timeout: 2)

        // Store cached token -> getAuthToken hits cache, getProfileUserInfo & getAccounts reflect it.
        identity.storeToken(
            ExtensionIdentity.CachedToken(
                token: "tok_abc",
                scopes: ["openid", "email"],
                expiresAt: Date().addingTimeInterval(3600),
                accountID: "acct-42",
                email: "user@example.com"
            ),
            extensionID: extID
        )

        let hitExp = expectation(description: "cached hit")
        var hitPayload: [String: Any]?
        identity.getAuthToken(details: ["interactive": false, "scopes": ["email"]], manifest: manifest, extensionID: extID, finish: { value in
            hitPayload = value as? [String: Any]
            hitExp.fulfill()
        }, fail: { error in
            XCTFail("Unexpected failure: \(error)")
            hitExp.fulfill()
        })
        wait(for: [hitExp], timeout: 2)
        XCTAssertEqual(hitPayload?["token"] as? String, "tok_abc")

        let profile = identity.getProfileUserInfo(extensionID: extID, canSeeEmail: true)
        XCTAssertEqual(profile["email"] as? String, "user@example.com")
        XCTAssertEqual(profile["id"] as? String, "acct-42")
        XCTAssertEqual(identity.getAccounts(extensionID: extID).first?["id"] as? String, "acct-42")
        // Without identity.email, nothing; another extension never sees this one's account.
        XCTAssertEqual(identity.getProfileUserInfo(extensionID: extID, canSeeEmail: false)["email"] as? String, "")
        let otherID = "id-other-\(UUID().uuidString)"
        XCTAssertEqual(identity.getProfileUserInfo(extensionID: otherID, canSeeEmail: true)["id"] as? String, "")
        XCTAssertTrue(identity.getAccounts(extensionID: otherID).isEmpty)

        // removeCachedAuthToken clears token and signs out account.
        identity.removeCachedAuthToken(token: "tok_abc", extensionID: extID)
        XCTAssertEqual(identity.getProfileUserInfo(extensionID: extID, canSeeEmail: true)["id"] as? String, "")
        XCTAssertTrue(identity.getAccounts(extensionID: extID).isEmpty)
    }

    // MARK: - chrome.devtools (HAR, resources, live content)

    @MainActor
    func testDevToolsHARAndInspectedWindowResources() async throws {
        let dt = ExtensionDevTools.shared
        let extID = "dt-ext-\(UUID().uuidString)"
        let browser = BrowserState.makeIncognito()
        let tab = browser.newTab(url: nil, select: true)
        defer {
            dt.extensionUnloaded(extID)
            dt.tabClosed(tab)
            tab.tearDown()
        }

        // HAR 1.2 entry formatting.
        let inFlight = ExtensionDevTools.InFlightRequest(
            id: "1",
            url: "https://example.com/app.js?v=2",
            method: "GET",
            headers: ["Accept": "*/*"]
        )
        inFlight.status = 200
        inFlight.statusText = "OK"
        inFlight.mimeType = "application/javascript"
        inFlight.bodySize = 128
        inFlight.responseUptime = inFlight.startUptime + 0.01
        let harEntry = inFlight.harEntry(finishedUptime: inFlight.startUptime + 0.025)
        let req = try XCTUnwrap(harEntry["request"] as? [String: Any])
        XCTAssertEqual(req["url"] as? String, "https://example.com/app.js?v=2")
        XCTAssertEqual((req["queryString"] as? [[String: String]])?.first?["name"], "v")
        let resp = try XCTUnwrap(harEntry["response"] as? [String: Any])
        XCTAssertEqual(resp["status"] as? Int, 200)

        let harLog = ExtensionDevTools.buildHARLog(entries: [harEntry], pageURL: "https://example.com/", pageTitle: "Example", version: "0.5.3")
        XCTAssertEqual(harLog["version"] as? String, "1.2")
        XCTAssertEqual((harLog["entries"] as? [[String: Any]])?.count, 1)

        // Watch/unwatch lifecycle and live page resource collection + content read.
        tab.wake()
        dt.watch(tab: tab, extensionID: extID)
        XCTAssertTrue(dt.isWatching(tabID: tab.id))

        let webView = try XCTUnwrap(tab.webView)
        webView.loadHTMLString("<!doctype html><html><head><title>DT</title></head><body><p>Hello DevTools</p></body></html>", baseURL: URL(string: "https://devtools.example/")!)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let t = try? await webView.evaluateJavaScript("document.title") as? String, t == "DT" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let resources: Any? = await withCheckedContinuation { cont in
            dt.getResources(tab: tab) { cont.resume(returning: $0) }
        }
        let resList = try XCTUnwrap(resources as? [[String: Any]])
        XCTAssertTrue(resList.contains { ($0["url"] as? String) == "https://devtools.example/" })

        let content: Any? = try await withCheckedThrowingContinuation { cont in
            dt.getResourceContent(tab: tab, url: "https://devtools.example/", finish: { cont.resume(returning: $0) }, fail: { cont.resume(throwing: $0) })
        }
        let contentDict = try XCTUnwrap(content as? [String: Any])
        XCTAssertTrue((contentDict["content"] as? String ?? "").contains("Hello DevTools"))

        dt.unwatch(tabID: tab.id, extensionID: extID)
        XCTAssertFalse(dt.isWatching(tabID: tab.id))
    }

    // MARK: - chrome.gcm & chrome.instanceID

    func testGCMProtobufWireFramingAndValidation() throws {
        // Checkin request encodes non-empty protobuf and response decodes android_id + security_token.
        let reqData = GCMWire.encodeCheckinRequest(existing: nil)
        XCTAssertFalse(reqData.isEmpty)

        var respWriter = GCMProto.Writer()
        respWriter.writeBool(1, true)
        respWriter.writeFixed64(7, 1234567890123456789)
        respWriter.writeFixed64(8, 9876543210987654321)
        let creds = try XCTUnwrap(GCMWire.decodeCheckinResponse(respWriter.data))
        XCTAssertEqual(creds.androidID, 1234567890123456789)
        XCTAssertEqual(creds.securityToken, 9876543210987654321)

        // Login request + MCS framing & fragmented parsing.
        let loginPayload = GCMWire.encodeLoginRequest(credentials: creds, receivedPersistentIDs: ["pid-1"])
        XCTAssertFalse(loginPayload.isEmpty)
        let msg = GCMWire.DataMessage(
            id: "m1",
            from: "sender-1",
            to: "dest-1",
            category: "ext-abc",
            collapseKey: "ck",
            appData: ["hello": "world", "subtype": "ext-abc"],
            persistentID: "pid-42",
            ttl: 3600,
            sent: 1700000000,
            regID: "reg-tok",
            rawData: nil
        )
        let framed = GCMWire.frame(tag: GCMWire.dataMessageStanzaTag, payload: GCMWire.encodeDataMessage(msg), includeVersion: true)
        var buffer = Data(framed.prefix(3))
        var expectVer = true
        XCTAssertNil(GCMWire.consumeFrame(from: &buffer, expectVersionByte: &expectVer))
        buffer.append(framed.dropFirst(3))
        let parsed = try XCTUnwrap(GCMWire.consumeFrame(from: &buffer, expectVersionByte: &expectVer))
        XCTAssertFalse(expectVer)
        XCTAssertEqual(parsed.tag, GCMWire.dataMessageStanzaTag)
        XCTAssertTrue(buffer.isEmpty)

        let decodedMsg = GCMWire.decodeDataMessage(parsed.payload)
        XCTAssertEqual(decodedMsg.id, "m1")
        XCTAssertEqual(decodedMsg.from, "sender-1")
        XCTAssertEqual(decodedMsg.to, "dest-1")
        XCTAssertEqual(decodedMsg.category, "ext-abc")
        XCTAssertEqual(decodedMsg.collapseKey, "ck")
        XCTAssertEqual(decodedMsg.appData["hello"], "world")
        XCTAssertEqual(decodedMsg.persistentID, "pid-42")
        XCTAssertEqual(decodedMsg.ttl, 3600)

        // register3 response parsing.
        XCTAssertEqual(try GCMWire.parseRegisterResponse("token=abc123\n").get(), "abc123")
        XCTAssertEqual(try GCMWire.parseRegisterResponse("deleted=abc123").get(), "abc123")
        XCTAssertThrowsError(try GCMWire.parseRegisterResponse("Error=INVALID_PARAMETERS").get())

        // gcm.send validation.
        let ok = try ExtensionGCM.validateSendMessage([
            "destinationId": "12345@gcm.googleapis.com",
            "messageId": "msg-1",
            "timeToLive": 120,
            "data": ["k": "v"],
        ])
        XCTAssertEqual(ok.messageID, "msg-1")
        XCTAssertEqual(ok.ttl, 120)
        XCTAssertThrowsError(try ExtensionGCM.validateSendMessage([
            "destinationId": "d", "messageId": "m", "data": ["google.reserved": "1"],
        ]))
        XCTAssertThrowsError(try ExtensionGCM.validateSendMessage([
            "destinationId": "d", "messageId": "m", "timeToLive": 99999, "data": [:],
        ]))
        XCTAssertThrowsError(try ExtensionGCM.validateSendMessage([
            "destinationId": "d", "messageId": "m", "data": ["big": String(repeating: "x", count: 4100)],
        ]))
    }

    func testGCMAndInstanceIDLifecycleAndInboundRouting() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gcm-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        var capturedBodies: [String] = []
        var sentFrames: [Data] = []
        var events: [(event: String, args: [Any], extID: String)] = []

        let gcm = ExtensionGCM(
            file: file,
            http: { req in
                if req.url == GCMWire.checkinURL {
                    var w = GCMProto.Writer()
                    w.writeBool(1, true)
                    w.writeFixed64(7, 111222333)
                    w.writeFixed64(8, 444555666)
                    return (w.data, 200)
                }
                let body = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
                capturedBodies.append(body)
                if body.contains("delete=true") {
                    return (Data("deleted=ok".utf8), 200)
                }
                return (Data("token=tok-\(capturedBodies.count)".utf8), 200)
            },
            outboundOverride: { frame in
                sentFrames.append(frame)
                return true
            },
            eventSink: { ev, args, ext in
                events.append((ev, args, ext))
            },
            allowLiveMCS: false
        )

        let extID = "ext-push-1"
        // instanceID.getID & getCreationTime
        XCTAssertEqual(gcm.getCreationTime(extensionID: extID), 0)
        let id1 = gcm.getID(extensionID: extID)
        XCTAssertEqual(id1.count, 11)
        XCTAssertEqual(gcm.getID(extensionID: extID), id1)
        XCTAssertGreaterThan(gcm.getCreationTime(extensionID: extID), 0)

        // instanceID.getToken (cached on second call) & deleteToken
        let tok1 = try await gcm.getToken(extensionID: extID, authorizedEntity: "999", scope: "GCM")
        XCTAssertEqual(tok1, "tok-1")
        let tok1Cached = try await gcm.getToken(extensionID: extID, authorizedEntity: "999", scope: "GCM")
        XCTAssertEqual(tok1Cached, tok1)
        XCTAssertEqual(capturedBodies.count, 1)
        XCTAssertTrue(capturedBodies[0].contains("appid=\(id1)"))
        XCTAssertTrue(capturedBodies[0].contains("X-scope=GCM"))
        try await gcm.deleteToken(extensionID: extID, authorizedEntity: "999", scope: "GCM")

        // gcm.register & gcm.send
        let regID = try await gcm.register(extensionID: extID, senderIDs: ["10001"])
        XCTAssertTrue(regID.hasPrefix("tok-"))
        let msgID = try await gcm.send(extensionID: extID, message: [
            "destinationId": "10001@gcm.googleapis.com",
            "messageId": "up-1",
            "data": ["action": "ping"],
        ])
        XCTAssertEqual(msgID, "up-1")
        XCTAssertEqual(sentFrames.count, 1)

        // Inbound message, duplicate persistentID ignored, deleted_messages, send_error, token refresh.
        gcm.handleInboundDataMessage(GCMWire.DataMessage(
            id: "in-1", from: "10001", to: "", category: extID, collapseKey: "sync",
            appData: ["subtype": extID, "foo": "bar", "google.sent_time": "123"],
            persistentID: "p-1"
        ))
        gcm.handleInboundDataMessage(GCMWire.DataMessage(
            id: "in-1", from: "10001", to: "", category: extID, collapseKey: "sync",
            appData: ["subtype": extID, "foo": "bar"],
            persistentID: "p-1"
        ))
        gcm.handleInboundDataMessage(GCMWire.DataMessage(
            id: "in-2", from: "10001", to: "", category: extID,
            appData: ["subtype": extID, "message_type": "deleted_messages"],
            persistentID: "p-2"
        ))
        gcm.handleInboundDataMessage(GCMWire.DataMessage(
            id: "in-3", from: "10001", to: "", category: extID,
            appData: ["subtype": extID, "message_type": "send_error", "google.message_id": "up-1", "error": "QuotaExceeded"],
            persistentID: "p-3"
        ))
        gcm.handleInboundDataMessage(GCMWire.DataMessage(
            id: "in-4", from: "10001", to: "", category: extID,
            appData: ["subtype": extID, "CMD": "RST"],
            persistentID: "p-4"
        ))

        XCTAssertEqual(events.map(\.event), [
            "gcm.onMessage",
            "gcm.onMessagesDeleted",
            "gcm.onSendError",
            "instanceID.onTokenRefresh",
        ])
        let delivered = try XCTUnwrap(events[0].args.first as? [String: Any])
        XCTAssertEqual(delivered["from"] as? String, "10001")
        XCTAssertEqual(delivered["collapseKey"] as? String, "sync")
        let deliveredData = try XCTUnwrap(delivered["data"] as? [String: String])
        XCTAssertEqual(deliveredData, ["foo": "bar"])

        let sendErr = try XCTUnwrap(events[2].args.first as? [String: Any])
        XCTAssertEqual(sendErr["messageId"] as? String, "up-1")
        XCTAssertEqual(sendErr["errorMessage"] as? String, "QuotaExceeded")

        try await gcm.unregister(extensionID: extID)
        try await gcm.deleteID(extensionID: extID)
        XCTAssertEqual(gcm.getCreationTime(extensionID: extID), 0)
    }

    // MARK: - chrome.storage.sync (ExtensionSyncStorage + Firefox Sync merge)

    /// Uninstalling leaves an account's `storage.sync` data alone (removing it would sync as a
    /// deletion on every device), so reinstalling gets it back; without an account it goes.
    func testUninstallingKeepsSyncedStorageOnlyWithAnAccount() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ext-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExtensionSyncStorage(file: file, emitEvents: false)
        let manifest: [String: Any] = ["browser_specific_settings": ["gecko": ["id": "addon@example.org"]]]
        store.extensionLoaded("local-id", manifest: manifest)
        _ = try store.set(items: ["theme": "dark"], extensionID: "local-id", manifest: manifest)

        store.extensionUninstalled("local-id", keepingSyncedData: true)
        XCTAssertEqual(store.allStores()["addon@example.org"]?.isEmpty, false)
        let base = store.allStores()["addon@example.org"]!
        // The next sync sees no change here, so nothing is deleted on the server.
        XCTAssertEqual(ExtensionStores.merge(base: base, local: base, remote: base).1, false)
        // Reinstalled: the settings are back.
        store.extensionLoaded("local-id", manifest: manifest)
        XCTAssertEqual(store.get(keys: "theme", extensionID: "local-id", manifest: manifest)["theme"] as? String, "dark")

        // The extension clearing its own storage is still a deletion.
        _ = store.clear(extensionID: "local-id", manifest: manifest)
        let (merged, upload) = ExtensionStores.merge(base: base, local: store.allStores()["addon@example.org"] ?? [:], remote: base)
        XCTAssertTrue(merged.isEmpty)
        XCTAssertTrue(upload)

        _ = try store.set(items: ["theme": "dark"], extensionID: "local-id", manifest: manifest)
        store.extensionUninstalled("local-id", keepingSyncedData: false)
        XCTAssertNil(store.allStores()["addon@example.org"])
    }

    func testExtensionSyncStorageCRUDQuotasAndThreeWayMerge() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ext-sync-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        let store = ExtensionSyncStorage(file: file, emitEvents: false)
        let manifest: [String: Any] = ["browser_specific_settings": ["gecko": ["id": "addon@example.org"]]]
        XCTAssertEqual(ExtensionSyncStorage.syncKey(extensionID: "local-id", manifest: manifest), "addon@example.org")

        // CRUD & defaults
        let setChanges = try store.set(items: ["theme": "dark", "count": 3], extensionID: "local-id", manifest: manifest)
        XCTAssertEqual(setChanges.count, 2)
        XCTAssertEqual(store.get(keys: "theme", extensionID: "local-id", manifest: manifest)["theme"] as? String, "dark")
        let withDefault = store.get(keys: ["theme": "light", "missing": 99], extensionID: "local-id", manifest: manifest)
        XCTAssertEqual(withDefault["theme"] as? String, "dark")
        XCTAssertEqual(withDefault["missing"] as? Int, 99)
        XCTAssertEqual(store.getKeys(extensionID: "local-id", manifest: manifest), ["count", "theme"])
        XCTAssertGreaterThan(store.getBytesInUse(keys: nil, extensionID: "local-id", manifest: manifest), 0)

        // One-time migration does not clobber existing keys.
        store.seedFromLocalIfNeeded(["theme": "light", "legacy": true], extensionID: "local-id", manifest: manifest)
        XCTAssertTrue(store.isMigrated(extensionID: "local-id"))
        XCTAssertEqual(store.get(keys: "theme", extensionID: "local-id", manifest: manifest)["theme"] as? String, "dark")
        XCTAssertEqual(store.get(keys: "legacy", extensionID: "local-id", manifest: manifest)["legacy"] as? Bool, true)

        // Per-item quota enforced.
        XCTAssertThrowsError(try store.set(
            items: ["huge": String(repeating: "a", count: 9000)],
            extensionID: "local-id",
            manifest: manifest
        ))

        // Persistence roundtrip.
        let reloaded = ExtensionSyncStorage(file: file, emitEvents: false)
        XCTAssertEqual(reloaded.get(keys: "count", extensionID: "local-id", manifest: manifest)["count"] as? Int, 3)

        // Three-way per-key merge (Firefox Sync `extension-storage`).
        let base = ["a": "1", "b": "2", "c": "3", "d": "4"]
        let local = ["a": "10", "b": "2", "d": "40", "e": "5"] // changed a & d, deleted c, added e
        let remote = ["a": "1", "b": "20", "c": "3", "d": "400", "f": "6"] // changed b & d, added f
        let (merged, needsUpload) = ExtensionStores.merge(base: base, local: local, remote: remote)
        XCTAssertTrue(needsUpload)
        XCTAssertEqual(merged["a"], "10")    // local edit kept
        XCTAssertEqual(merged["b"], "20")    // remote edit adopted
        XCTAssertNil(merged["c"])            // local delete kept
        XCTAssertEqual(merged["d"], "400")   // concurrent edit: remote wins
        XCTAssertEqual(merged["e"], "5")     // local add kept
        XCTAssertEqual(merged["f"], "6")     // remote add adopted

        // Record JSON serialization roundtrip.
        let serialized = try ExtensionStores.serializeStore(merged)
        XCTAssertEqual(ExtensionStores.deserializeStore(serialized), merged)

        // applySync updates store.
        reloaded.applySync(["addon@example.org": merged])
        XCTAssertEqual(reloaded.get(keys: "b", extensionID: "local-id", manifest: manifest)["b"] as? Int, 20)
        _ = reloaded.remove(keys: ["b"], extensionID: "local-id", manifest: manifest)
        XCTAssertNil(reloaded.get(keys: "b", extensionID: "local-id", manifest: manifest)["b"])
        _ = reloaded.clear(extensionID: "local-id", manifest: manifest)
        XCTAssertTrue(reloaded.getKeys(extensionID: "local-id", manifest: manifest).isEmpty)
    }

    // MARK: - chrome.devtools (performance profiling & recorder)

    func testDevToolsPerformanceProfilingAndRecorder() throws {
        let dt = ExtensionDevTools.shared
        let tabID = UUID()
        let extID = "dt-rec-\(UUID().uuidString)"
        defer { dt.extensionUnloaded(extID) }

        XCTAssertNil(dt.updateProfilingState(tabID: tabID, isProfiling: false, emit: false))
        XCTAssertEqual(dt.updateProfilingState(tabID: tabID, isProfiling: true, emit: false), ExtensionDevTools.profilingStartedEvent)
        XCTAssertNil(dt.updateProfilingState(tabID: tabID, isProfiling: true, emit: false))
        XCTAssertEqual(dt.updateProfilingState(tabID: tabID, isProfiling: false, emit: false), ExtensionDevTools.profilingStoppedEvent)

        let plugin = try dt.registerRecorderPlugin(
            id: "p1", extensionID: extID, name: "Playwright Export", mediaType: "text/javascript", capabilities: ["stringify", "replay"]
        )
        XCTAssertEqual(plugin.name, "Playwright Export")
        XCTAssertEqual(dt.recorderPlugins(for: extID).count, 1)
        XCTAssertThrowsError(try dt.registerRecorderPlugin(id: "p2", extensionID: extID, name: " ", mediaType: "", capabilities: []))

        let view = try dt.registerRecorderView(id: "v1", extensionID: extID, title: "Replay View", pagePath: "replay.html")
        XCTAssertEqual(view.pagePath, "replay.html")
        XCTAssertEqual(dt.recorderViews(for: extID).count, 1)
        XCTAssertThrowsError(try dt.registerRecorderView(id: "v2", extensionID: extID, title: "", pagePath: "x.html"))

        dt.extensionUnloaded(extID)
        XCTAssertTrue(dt.recorderPlugins(for: extID).isEmpty)
        XCTAssertTrue(dt.recorderViews(for: extID).isEmpty)
    }

    // MARK: - chrome.debugger extended CDP domains (DOM, CSS, Target, Fetch, Page, Network, Runtime)

    @MainActor
    func testDebuggerExtendedDomainsDOMCSSTargetFetchAndCookies() async throws {
        let dbg = ExtensionDebugger.shared
        let browser = BrowserState.makeIncognito()
        let tab = browser.newTab(url: nil, select: true)
        let tabID = 9876
        let extID = "dbg-ext-\(UUID().uuidString)"
        defer {
            try? dbg.detachForTesting(tabID: tabID, extensionID: extID)
            tab.tearDown()
        }

        tab.wake()
        let webView = try XCTUnwrap(tab.webView)
        webView.loadHTMLString("""
        <!doctype html>
        <html>
          <head>
            <title>CDP Domains</title>
            <style>.hero { color: rgb(255, 0, 0); }</style>
          </head>
          <body>
            <div id="box" class="hero" style="padding: 8px;" data-k="v1">Hello CDP</div>
            <iframe name="sub" src="about:blank"></iframe>
          </body>
        </html>
        """, baseURL: URL(string: "https://cdp.example/")!)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let t = try? await webView.evaluateJavaScript("document.title") as? String, t == "CDP Domains" { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        try dbg.attachForTesting(tab: tab, tabID: tabID, extensionID: extID)

        func cdp(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
            let res: Any? = try await withCheckedThrowingContinuation { cont in
                do {
                    try dbg.sendCommandForTesting(tabID: tabID, extensionID: extID, method: method, params: params, finish: {
                        cont.resume(returning: $0)
                    }, fail: {
                        cont.resume(throwing: $0)
                    })
                } catch {
                    cont.resume(throwing: error)
                }
            }
            return (res as? [String: Any]) ?? [:]
        }

        // DOM.getDocument + querySelector + attributes + outerHTML + resolveNode + Runtime.callFunctionOn
        let doc = try await cdp("DOM.getDocument", ["depth": 1])
        let rootNode = try XCTUnwrap(doc["root"] as? [String: Any])
        let rootID = try XCTUnwrap(rootNode["nodeId"] as? Int)
        let q = try await cdp("DOM.querySelector", ["nodeId": rootID, "selector": "#box"])
        let boxID = try XCTUnwrap(q["nodeId"] as? Int)
        XCTAssertGreaterThan(boxID, 0)

        let attrs = try await cdp("DOM.getAttributes", ["nodeId": boxID])
        let attrList = try XCTUnwrap(attrs["attributes"] as? [String])
        XCTAssertTrue(attrList.contains("data-k"))
        XCTAssertTrue(attrList.contains("v1"))

        _ = try await cdp("DOM.setAttributeValue", ["nodeId": boxID, "name": "data-k", "value": "v2"])
        let outer = try await cdp("DOM.getOuterHTML", ["nodeId": boxID])
        XCTAssertTrue((outer["outerHTML"] as? String ?? "").contains("data-k=\"v2\""))

        let resolved = try await cdp("DOM.resolveNode", ["nodeId": boxID])
        let objID = try XCTUnwrap((resolved["object"] as? [String: Any])?["objectId"] as? String)
        let reqNode = try await cdp("DOM.requestNode", ["objectId": objID])
        XCTAssertEqual(reqNode["nodeId"] as? Int, boxID)

        let fnCall = try await cdp("Runtime.callFunctionOn", [
            "objectId": objID,
            "functionDeclaration": "function(suffix) { return this.textContent + suffix; }",
            "arguments": [["value": "!"]],
        ])
        XCTAssertEqual((fnCall["result"] as? [String: Any])?["value"] as? String, "Hello CDP!")

        // CSS.getComputedStyleForNode, getInlineStylesForNode, getMatchedStylesForNode, createStyleSheet
        let computed = try await cdp("CSS.getComputedStyleForNode", ["nodeId": boxID])
        let computedList = try XCTUnwrap(computed["computedStyle"] as? [[String: Any]])
        XCTAssertTrue(computedList.contains { ($0["name"] as? String) == "color" && ($0["value"] as? String) == "rgb(255, 0, 0)" })

        let matched = try await cdp("CSS.getMatchedStylesForNode", ["nodeId": boxID])
        let rules = try XCTUnwrap(matched["matchedCSSRules"] as? [[String: Any]])
        XCTAssertFalse(rules.isEmpty)

        let sheet = try await cdp("CSS.createStyleSheet")
        let sheetID = try XCTUnwrap(sheet["styleSheetId"] as? String)
        _ = try await cdp("CSS.setStyleSheetText", ["styleSheetId": sheetID, "text": "#box { opacity: 0.5; }"])

        // Page.getFrameTree includes child iframe; Page.printToPDF returns valid PDF.
        let frameTree = try await cdp("Page.getFrameTree")
        let treeObj = try XCTUnwrap(frameTree["frameTree"] as? [String: Any])
        let children = try XCTUnwrap(treeObj["childFrames"] as? [[String: Any]])
        XCTAssertEqual(children.count, 1)

        let pdf = try await cdp("Page.printToPDF")
        let pdfData = try XCTUnwrap(Data(base64Encoded: pdf["data"] as? String ?? ""))
        XCTAssertTrue(pdfData.starts(with: Data("%PDF".utf8)))

        // Network cookies
        let setRes = try await cdp("Network.setCookie", ["name": "cdp_tok", "value": "xyz", "url": "https://cdp.example/"])
        XCTAssertEqual(setRes["success"] as? Bool, true)
        let gotCookies = try await cdp("Network.getCookies", ["urls": ["https://cdp.example/"]])
        let cookieList = try XCTUnwrap(gotCookies["cookies"] as? [[String: Any]])
        XCTAssertTrue(cookieList.contains { ($0["name"] as? String) == "cdp_tok" && ($0["value"] as? String) == "xyz" })
        _ = try await cdp("Network.deleteCookies", ["name": "cdp_tok", "url": "https://cdp.example/"])

        // Fetch.enable / disable
        _ = try await cdp("Fetch.enable", ["patterns": [["urlPattern": "*"]]])
        _ = try await cdp("Fetch.disable")

        // Target.getTargets
        let targets = try await cdp("Target.getTargets")
        XCTAssertNotNil(targets["targetInfos"] as? [[String: Any]])
    }

    // MARK: - Shim verification (extension.getExtensionTabs, gcm, instanceID, storage.sync, devtools)

    func testCompatShimExposesNewAPIsAndGetExtensionTabs() throws {
        let js = JSContext()!
        var exception: String?
        js.exceptionHandler = { _, val in exception = val?.toString() }

        // Minimal mock environment mimicking a privileged extension page with WebKit's base namespaces.
        js.evaluateScript("""
        var globalThis = this;
        var location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext-1/bg.html' };
        var mockTabWin = { _tag: 'tabWindow' };
        var chrome = {
          runtime: { id: 'ext-1', getManifest: () => ({}), getURL: (p) => 'webkit-extension://ext-1/' + p, onMessage: { addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } }, sendMessage: () => Promise.resolve() },
          tabs: { create: () => Promise.reject(new Error('__tuff_api__:{"value":null}')), query: () => Promise.resolve([]), get: () => Promise.resolve(null), onRemoved: { addListener() {} } },
          storage: { local: { get: () => Promise.resolve({}) }, sync: { get: () => Promise.resolve({}) }, onChanged: { addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } } },
          extension: { getViews: (opts) => (opts && opts.type === 'tab') ? [mockTabWin] : [] },
          webNavigation: {},
          devtools: { inspectedWindow: { tabId: 1, eval: () => {} }, network: {}, panels: { create: () => {} } },
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(exception, "Compat shim threw: \(exception ?? "")")

        XCTAssertEqual(js.evaluateScript("chrome.extension.getExtensionTabs().length")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("chrome.extension.getExtensionTabs(1)[0]._tag")?.toString(), "tabWindow")
        XCTAssertEqual(js.evaluateScript("chrome.gcm.MAX_MESSAGE_SIZE")?.toInt32(), 4096)
        XCTAssertEqual(js.evaluateScript("typeof chrome.gcm.register")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.gcm.send")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.instanceID.getID")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.instanceID.getToken")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("chrome.storage.sync.QUOTA_BYTES")?.toInt32(), 102400)
        XCTAssertEqual(js.evaluateScript("typeof chrome.storage.sync.onChanged.addListener")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.devtools.performance.onProfilingStarted.addListener")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.devtools.performance.onProfilingStopped.addListener")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.devtools.recorder.createView")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.devtools.recorder.registerRecorderExtensionPlugin")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.devtools.panels.sources.onSelectionChanged.addListener")?.toString(), "function")
        XCTAssertEqual(js.evaluateScript("typeof chrome.webNavigation.onTabReplaced.addListener")?.toString(), "function")
    }

    // MARK: - DNR WebKit limits, browsingData.removeFormData, contentSettings.getResourceIdentifiers

    func testDNRLimitsMatchWebKitFigures() {
        let js = JSContext()!
        var exception: String?
        js.exceptionHandler = { _, val in exception = val?.toString() }
        js.evaluateScript("""
        var globalThis = this;
        var location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext-dnr/bg.html' };
        var chrome = {
          runtime: { id: 'ext-dnr', getManifest: () => ({}), getURL: (p) => p, onMessage: { addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } }, sendMessage: () => Promise.resolve() },
          tabs: { create: () => Promise.reject(new Error('__tuff_api__:{"value":null}')), query: () => Promise.resolve([]), onRemoved: { addListener() {} } },
          declarativeNetRequest: {},
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(exception, "Compat shim threw: \(exception ?? "")")

        for (key, expected) in ExtensionDNR.webKitLimits {
            XCTAssertEqual(
                Int(js.evaluateScript("chrome.declarativeNetRequest.\(key)")?.toInt32() ?? -1),
                expected,
                "Expected declarativeNetRequest.\(key) == \(expected)"
            )
        }
    }

    func testBrowsingDataFormDataMapsToSearchFieldRecentSearches() {
        let formOnly = ExtensionAPIBridge.websiteDataTypes(for: ["formData": true])
        XCTAssertEqual(formOnly, [WKWebsiteDataTypeSearchFieldRecentSearches])

        let withoutForm = ExtensionAPIBridge.websiteDataTypes(for: ["cookies": true, "formData": false])
        XCTAssertEqual(withoutForm, [WKWebsiteDataTypeCookies])
        XCTAssertFalse(withoutForm.contains(WKWebsiteDataTypeSearchFieldRecentSearches))
    }

    func testBrowsingDataSinceTakesOnlyNewerCookiesAndSparesExtensions() {
        let now = Date()
        func cookie(_ domain: String, _ name: String, createdAgo: TimeInterval) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: "/", .name: name, .value: "1"]
            properties[HTTPCookiePropertyKey("Created")] = now.addingTimeInterval(-createdAgo).timeIntervalSinceReferenceDate
            return HTTPCookie(properties: properties)!
        }
        let cookies = [
            cookie(".example.com", "old", createdAgo: 7200),
            cookie(".example.com", "new", createdAgo: 60),
            cookie("other.org", "new", createdAgo: 60),
            cookie("abcdefghijklmnop", "ext", createdAgo: 60),
        ]
        let since = now.addingTimeInterval(-3600)
        let protected: Set<String> = ["abcdefghijklmnop"]
        let all = ExtensionAPIBridge.cookiesToRemove(cookies, since: since, protected: protected, origins: nil, excluded: nil)
        XCTAssertEqual(all.map { "\($0.domain) \($0.name)" }, [".example.com new", "other.org new"])

        let onlyExample = ExtensionAPIBridge.cookiesToRemove(
            cookies, since: since, protected: protected, origins: ["www.example.com"], excluded: nil
        )
        XCTAssertEqual(onlyExample.map(\.name), ["new"])
        XCTAssertEqual(onlyExample.first?.domain, ".example.com")

        let notExample = ExtensionAPIBridge.cookiesToRemove(
            cookies, since: since, protected: protected, origins: nil, excluded: ["example.com"]
        )
        XCTAssertEqual(notExample.map(\.domain), ["other.org"])

        // Service workers can't be removed by date in WebKit, so a dated call never includes them.
        XCTAssertFalse(ExtensionAPIBridge.datedStorageTypes.contains(WKWebsiteDataTypeServiceWorkerRegistrations))
        XCTAssertFalse(ExtensionAPIBridge.browsingDataHostMatches("x-extension", protected: [], origins: nil, excluded: nil))
    }

    func testContentSettingsGetResourceIdentifiers() throws {
        let plugins = try ExtensionContentSettings.shared.getResourceIdentifiers(type: "plugins")
        XCTAssertEqual(plugins, [])

        for other in ["cookies", "images", "javascript", "location", "popups", "notifications", "microphone", "camera", "unsandboxedPlugins", "automaticDownloads", "autoVerify", "clipboard", "sound"] {
            let ids = try ExtensionContentSettings.shared.getResourceIdentifiers(type: other)
            XCTAssertNil(ids, "Expected nil (undefined) for \(other)")
        }

        XCTAssertThrowsError(try ExtensionContentSettings.shared.getResourceIdentifiers(type: "nonexistentType"))
    }

    // MARK: - devtools.panels.sources.onSelectionChanged

    func testDevToolsSourcesSelectionTrackingAndDeduplication() {
        let devTools = ExtensionDevTools.shared
        let tabID = UUID()
        let first = ExtensionDevTools.SourcesSelection(url: "https://example.com/app.js", startLine: 10, startColumn: 2, endLine: 10, endColumn: 14)
        let second = ExtensionDevTools.SourcesSelection(url: "https://example.com/app.js", startLine: 12, startColumn: 0, endLine: 15, endColumn: 4)

        XCTAssertTrue(devTools.updateSourcesSelection(tabID: tabID, selection: first, emit: false))
        XCTAssertFalse(devTools.updateSourcesSelection(tabID: tabID, selection: first, emit: false))
        XCTAssertTrue(devTools.updateSourcesSelection(tabID: tabID, selection: second, emit: false))
        XCTAssertEqual(second.dictionary["url"] as? String, "https://example.com/app.js")
        XCTAssertEqual(second.dictionary["startLine"] as? Int, 12)
        XCTAssertEqual(second.dictionary["endLine"] as? Int, 15)
    }

    // MARK: - webRequest blocking (onBeforeRequest, onBeforeSendHeaders, onHeadersReceived, filterResponseData)

    @MainActor
    func testWebRequestBlockingNavigationsAndPageRequests() async throws {
        let wr = ExtensionWebRequestBlocking.shared
        let extID = "wr-block-\(UUID().uuidString)"
        defer {
            wr.requestResolverOverride = nil
            wr.filterResolverOverride = nil
            wr.extensionUnloaded(extID)
        }

        XCTAssertFalse(wr.hasRequestInterceptors)
        XCTAssertFalse(wr.hasResponseInterceptors)

        wr.register(phase: .beforeRequest, extensionID: extID, urls: ["https://blocked.example/*", "https://redir.example/*", "https://modify.example/*", "https://filter.example/*"], types: ["main_frame", "xmlhttprequest"], extraInfoSpec: ["blocking"])
        wr.register(phase: .beforeSendHeaders, extensionID: extID, urls: ["https://modify.example/*"], types: ["main_frame", "xmlhttprequest"], extraInfoSpec: ["blocking", "requestHeaders"])
        wr.register(phase: .headersReceived, extensionID: extID, urls: ["https://modify.example/*", "https://resp-redir.example/*", "https://filter.example/*"], types: ["main_frame", "xmlhttprequest"], extraInfoSpec: ["blocking", "responseHeaders"])

        XCTAssertTrue(wr.hasRequestInterceptors)
        XCTAssertTrue(wr.hasResponseInterceptors)
        XCTAssertTrue(wr.hasPageInterceptors)

        wr.requestResolverOverride = { phase, _, details in
            let url = details["url"] as? String ?? ""
            let reqID = details["requestId"] as? String ?? ""
            switch phase {
            case .beforeRequest:
                if url.contains("blocked.example") { return ["cancel": true] }
                if url.contains("redir.example") { return ["redirectUrl": "https://dest.example/landing"] }
                if url.contains("filter.example") {
                    wr.attachResponseFilter(requestID: reqID, extensionID: extID)
                    return nil
                }
                return nil
            case .beforeSendHeaders:
                if url.contains("modify.example") {
                    var hdrs = details["requestHeaders"] as? [[String: String]] ?? []
                    hdrs.append(["name": "X-Tuff-Test", "value": "injected"])
                    return ["requestHeaders": hdrs]
                }
                return nil
            case .headersReceived:
                if url.contains("resp-redir.example") { return ["redirectUrl": "https://after-headers.example/ok"] }
                if url.contains("modify.example") {
                    return ["responseHeaders": [["name": "X-Custom-Resp", "value": "patched"], ["name": "Content-Disposition", "value": "attachment; filename=\"test.bin\""]]]
                }
                return nil
            case .authRequired:
                return nil
            }
        }

        // 1. onBeforeRequest cancel
        let cancelDecision = await wr.resolveNavigationRequest(request: URLRequest(url: URL(string: "https://blocked.example/ad")!), isMainFrame: true, tab: nil, webView: nil)
        guard case .cancel = cancelDecision else { return XCTFail("Expected .cancel") }

        // 2. onBeforeRequest redirectUrl
        let redirDecision = await wr.resolveNavigationRequest(request: URLRequest(url: URL(string: "https://redir.example/go")!), isMainFrame: true, tab: nil, webView: nil)
        guard case .redirect(let target) = redirDecision else { return XCTFail("Expected .redirect") }
        XCTAssertEqual(target.absoluteString, "https://dest.example/landing")

        // 3. onBeforeSendHeaders requestHeaders modification + loop prevention on re-issued request
        let modDecision = await wr.resolveNavigationRequest(request: URLRequest(url: URL(string: "https://modify.example/api")!), isMainFrame: true, tab: nil, webView: nil)
        guard case .modifyHeaders(let modifiedReq) = modDecision else { return XCTFail("Expected .modifyHeaders") }
        XCTAssertEqual(modifiedReq.value(forHTTPHeaderField: "X-Tuff-Test"), "injected")
        // Re-issuing the modified request passes straight through without looping.
        let reissued = await wr.resolveNavigationRequest(request: modifiedReq, isMainFrame: true, tab: nil, webView: nil)
        guard case .allow = reissued else { return XCTFail("Expected reissued request to be allowed") }

        // 4. onHeadersReceived redirectUrl & responseHeaders
        let respRedirHTTP = HTTPURLResponse(url: URL(string: "https://resp-redir.example/start")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
        let respRedir = await wr.resolveNavigationResponse(response: respRedirHTTP, isMainFrame: true, tab: nil, webView: nil)
        guard case .redirect(let afterURL) = respRedir else { return XCTFail("Expected .redirect from onHeadersReceived") }
        XCTAssertEqual(afterURL.absoluteString, "https://after-headers.example/ok")

        let respModHTTP = HTTPURLResponse(url: URL(string: "https://modify.example/file")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        let respMod = await wr.resolveNavigationResponse(response: respModHTTP, isMainFrame: true, tab: nil, webView: nil)
        guard case .download = respMod else { return XCTFail("Expected .download from modified Content-Disposition") }

        // 5. In-page fetch / XHR resolution + filterResponseData chaining
        let pagePre = await wr.resolvePageBeforeRequest(urlString: "https://filter.example/data", method: "GET", headers: [], resourceType: "xmlhttprequest", tab: nil)
        XCTAssertEqual(pagePre["action"] as? String, "allow")
        XCTAssertEqual(pagePre["needsResponseHook"] as? Bool, true)
        let pageReqID = try XCTUnwrap(pagePre["requestId"] as? String)
        XCTAssertTrue(wr.hasAttachedFilter(requestID: pageReqID))

        let pagePost = await wr.resolvePageHeadersReceived(
            requestID: pageReqID,
            urlString: "https://filter.example/data",
            method: "GET",
            statusCode: 200,
            statusLine: "HTTP/1.1 200 OK",
            responseHeaders: [["name": "Content-Type", "value": "text/plain"]],
            resourceType: "xmlhttprequest",
            tab: nil
        )
        XCTAssertEqual(pagePost["filterActive"] as? Bool, true)

        wr.filterResolverOverride = { _, _, input in
            let text = String(decoding: input, as: UTF8.self).uppercased()
            return Data(text.utf8)
        }
        let filtered = await wr.applyResponseFilter(requestID: pageReqID, data: Data("hello filter".utf8))
        XCTAssertEqual(String(decoding: filtered, as: UTF8.self), "HELLO FILTER")
    }

    func testCompatShimWebRequestFilterResponseDataStreamFilter() throws {
        let js = JSContext()!
        var exception: String?
        js.exceptionHandler = { _, val in exception = val?.toString() }

        js.evaluateScript("""
        var globalThis = this;
        var location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext-wr/bg.html' };
        var __apiCalls = [];
        var __msgListeners = [];
        var makeEvent = () => {
          const s = new Set();
          return {
            addListener(fn) { s.add(fn); },
            removeListener(fn) { s.delete(fn); },
            hasListener(fn) { return s.has(fn); },
            hasListeners() { return s.size > 0; },
          };
        };
        var chrome = {
          runtime: {
            id: 'ext-wr',
            getManifest: () => ({}),
            getURL: (p) => p,
            onMessage: {
              addListener(fn) { __msgListeners.push(fn); },
              removeListener(fn) {},
              hasListener() { return false; },
              hasListeners() { return __msgListeners.length > 0; },
            },
            sendMessage: () => Promise.resolve(),
          },
          tabs: {
            create: (opts) => {
              __apiCalls.push(opts && opts.url);
              return Promise.reject(new Error('__tuff_api__:{"value":null}'));
            },
            query: () => Promise.resolve([]),
            onRemoved: makeEvent(),
          },
          webRequest: {
            onBeforeRequest: makeEvent(),
            onBeforeSendHeaders: makeEvent(),
            onHeadersReceived: makeEvent(),
            onAuthRequired: makeEvent(),
          },
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(exception, "Compat shim threw: \(exception ?? "")")

        XCTAssertEqual(js.evaluateScript("typeof browser.webRequest.filterResponseData")?.toString(), "function")

        // Exercise StreamFilter lifecycle: suspend -> receive -> resume -> onstart -> ondata -> write -> onstop -> close.
        js.evaluateScript("""
        var events = [];
        var filter = browser.webRequest.filterResponseData('req-42');
        filter.onstart = () => events.push('start:' + filter.status);
        filter.ondata = (ev) => {
          const bytes = new Uint8Array(ev.data);
          events.push('data:' + bytes.length);
          const out = new Uint8Array(bytes.length);
          for (let i = 0; i < bytes.length; i++) out[i] = bytes[i] ^ 0x20;
          filter.write(out);
        };
        filter.onstop = () => {
          events.push('stop:' + filter.status);
          filter.close();
          events.push('afterClose:' + filter.status);
        };
        // Simulate ExtensionEventPush delivering 'webRequest.__filterData' for 'abc' (base64 'YWJj').
        for (const fn of __msgListeners) {
          fn({ __tuffEvent: 'webRequest.__filterData', __tuffDelivery: 'd-1', args: [{ requestId: 'req-42', dataBase64: 'YWJj' }] }, { url: '__tuff_events.html' });
        }
        """)
        // Drain microtasks in JSC by evaluating a trivial expression.
        _ = js.evaluateScript("events.join(',')")
        // Verify attachResponseFilter was called and StreamFilter methods exist.
        let calls = js.evaluateScript("__apiCalls.join('|')")?.toString() ?? ""
        XCTAssertTrue(calls.contains("tuff-api://webRequest/attachResponseFilter"), "Expected attachResponseFilter call, got: \(calls)")
    }

    // MARK: - chrome.debugger JS Debugger domain (headless _WKInspector + WI.mainTarget.DebuggerAgent)

    @MainActor
    func testDebuggerJSBreakpointsAndSteppingViaHeadlessInspector() async throws {
        let browser = BrowserState.makeIncognito()
        let tab = browser.newTab(url: nil, select: true)
        let dbg = ExtensionDebugger.shared
        let extID = "cdp-js-dbg-\(UUID().uuidString)"
        let tabID = 4242
        var recordedEvents: [(String, [String: Any])] = []

        defer {
            dbg.testEventSink = nil
            try? dbg.detachForTesting(tabID: tabID, extensionID: extID)
            tab.tearDown()
        }

        dbg.testEventSink = { _, method, params in
            recordedEvents.append((method, params))
        }

        tab.wake()
        let webView = try XCTUnwrap(tab.webView)
        let html = """
        <!doctype html><html><body><script>
        function computeAnswer(x) {
          var doubled = x * 2;
          return doubled + 1;
        }
        window.__ready = true;
        </script></body></html>
        """
        webView.loadHTMLString(html, baseURL: URL(string: "https://jsdbg.example/index.html")!)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let ready = try? await webView.evaluateJavaScript("window.__ready") as? Bool, ready { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        try dbg.attachForTesting(tab: tab, tabID: tabID, extensionID: extID)

        func cdp(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
            try await withCheckedThrowingContinuation { cont in
                do {
                    try dbg.sendCommandForTesting(tabID: tabID, extensionID: extID, method: method, params: params, finish: { value in
                        cont.resume(returning: value as? [String: Any] ?? [:])
                    }, fail: { err in
                        cont.resume(throwing: err)
                    })
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        // 1. Debugger.enable connects headless _WKInspector without showing any UI window.
        let enabled = try await cdp("Debugger.enable")
        XCTAssertNotNil(enabled["debuggerId"] as? String)
        XCTAssertNotNil(ExtensionDevTools.inspectorFrontendWebView(for: webView))

        // Wait briefly for Debugger.scriptParsed event for the page script. A script Tuff injects into
        // the page is reported under the page's URL as well, so the page's own is the reported one whose
        // source has the function.
        var scriptID = ""
        var scriptSource = ""
        let scriptDeadline = Date().addingTimeInterval(3)
        while scriptSource.isEmpty, Date() < scriptDeadline {
            var seen: Set<String> = []
            for (method, params) in recordedEvents where method == "Debugger.scriptParsed" {
                guard (params["url"] as? String ?? "").contains("jsdbg.example"),
                      let id = params["scriptId"] as? String, seen.insert(id).inserted else { continue }
                // 2. Debugger.getScriptSource returns the loaded script text.
                if let source = try? await cdp("Debugger.getScriptSource", ["scriptId": id])["scriptSource"] as? String,
                   source.contains("computeAnswer") {
                    scriptID = id
                    scriptSource = source
                    break
                }
            }
            if scriptSource.isEmpty { try await Task.sleep(nanoseconds: 30_000_000) }
        }
        XCTAssertFalse(scriptID.isEmpty, "the page's script wasn't reported among the scripts for its URL")

        // 3. Debugger.setBreakpointByUrl sets a real breakpoint on `return doubled + 1;`.
        let bpRes = try await cdp("Debugger.setBreakpointByUrl", [
            "url": "https://jsdbg.example/index.html",
            "lineNumber": 3,
        ])
        let bpID = try XCTUnwrap(bpRes["breakpointId"] as? String)
        XCTAssertFalse(bpID.isEmpty)

        // 4. Trigger computeAnswer(21) asynchronously via setTimeout so evaluateJavaScript doesn't block while paused!
        _ = try await webView.evaluateJavaScript("setTimeout(() => { window.__ans = computeAnswer(21); }, 10); true;")

        // Wait for Debugger.paused event.
        let pauseDeadline = Date().addingTimeInterval(4)
        while Date() < pauseDeadline {
            if recordedEvents.contains(where: { $0.0 == "Debugger.paused" }) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let paused = try XCTUnwrap(recordedEvents.first(where: { $0.0 == "Debugger.paused" }))
        let frames = try XCTUnwrap(paused.1["callFrames"] as? [[String: Any]])
        XCTAssertFalse(frames.isEmpty)
        let topFrameID = try XCTUnwrap(frames.first?["callFrameId"] as? String)

        // 5. Debugger.evaluateOnCallFrame inspects local variable `doubled` (42) while paused!
        let evalRes = try await cdp("Debugger.evaluateOnCallFrame", [
            "callFrameId": topFrameID,
            "expression": "doubled",
            "returnByValue": true,
        ])
        XCTAssertEqual((evalRes["result"] as? [String: Any])?["value"] as? Int, 42)

        // 6. Debugger.stepOver & Debugger.resume finish execution cleanly.
        _ = try await cdp("Debugger.stepOver")
        _ = try await cdp("Debugger.resume")

        let resumeDeadline = Date().addingTimeInterval(4)
        while Date() < resumeDeadline {
            if let ans = try? await webView.evaluateJavaScript("window.__ans") as? Int, ans == 43 { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let finalAns = try await webView.evaluateJavaScript("window.__ans") as? Int
        XCTAssertEqual(finalAns, 43)

        // 7. Debugger.removeBreakpoint & Debugger.disable clean up cleanly.
        _ = try await cdp("Debugger.removeBreakpoint", ["breakpointId": bpID])
        _ = try await cdp("Debugger.disable")
    }

    // MARK: - Section M P0 extension security fixes

    func testThemeInstallIDRejectsTraversalNonHTTPSAndCollisions() throws {
        let httpsURL = URL(string: "https://addons.mozilla.org/theme.xpi")!
        let httpURL = URL(string: "http://addons.mozilla.org/theme.xpi")!
        let fileURL = URL(fileURLWithPath: "/tmp/theme.xpi")

        XCTAssertThrowsError(try ExtensionManager.themeRecordID(geckoID: "theme@example", url: httpURL, existing: []))
        XCTAssertThrowsError(try ExtensionManager.themeRecordID(geckoID: "theme@example", url: fileURL, existing: []))

        // Path traversal Gecko IDs must produce a safe 32-char a-p generated ID, never raw `.` or `..`.
        for evil in [".", "..", "../../Library/LaunchAgents", "a/b/c"] {
            let id = try ExtensionManager.themeRecordID(geckoID: evil, url: httpsURL, existing: [])
            XCTAssertEqual(id.count, 32)
            XCTAssertFalse(id.contains("/"))
            XCTAssertFalse(id.contains("."))
            XCTAssertTrue(id.allSatisfy { ("a"..."p").contains($0) })
        }

        // Colliding with an installed non-theme extension must throw.
        let existingExt = ExtensionRecord(
            id: "existing-ext-id", source: .firefox, storeID: nil, name: "Existing",
            version: "1.0", enabled: true, path: nil, geckoID: "real-ext@example.org"
        )
        XCTAssertThrowsError(try ExtensionManager.themeRecordID(geckoID: "real-ext@example.org", url: httpsURL, existing: [existingExt]))
    }

    @MainActor
    func testWhenClickedSiteAccessGrantsTheClickedSiteUntilTheTabLeavesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("click-access-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try #"{"manifest_version":3,"name":"Click access","version":"1.0","host_permissions":["https://*.example.com/*"]}"#
            .write(to: directory.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        configuration.defaultWebsiteDataStore = .nonPersistent()
        let controller = WKWebExtensionController(configuration: configuration)
        let webExtension = try await WKWebExtension(resourceBaseURL: directory)
        let context = WKWebExtensionContext(for: webExtension)
        context.uniqueIdentifier = "click-access-\(UUID().uuidString)"
        var record = ExtensionRecord(id: context.uniqueIdentifier, source: .unpacked, name: "Click access", version: "1.0", enabled: true)
        record.siteAccess = .onClick
        ExtensionManager.grantPermissions(to: context, webExtension: webExtension, record: record)
        try controller.load(context)
        let access = ExtensionClickAccess.shared
        defer {
            access.extensionUnloaded(context.uniqueIdentifier)
            try? controller.unload(context)
        }
        let page = URL(string: "https://www.example.com/a")!
        let other = URL(string: "https://other.org/")!
        XCTAssertFalse(context.hasAccess(to: page))

        // A click on a site it doesn't ask for gives nothing.
        let elsewhere = Tab(url: other)
        access.invoked(context, record: record, in: elsewhere)
        XCTAssertTrue(access.patterns(for: context.uniqueIdentifier).isEmpty)

        // A click on one it asks for gives that site, and only it.
        let tab = Tab(url: page)
        access.invoked(context, record: record, in: tab)
        XCTAssertEqual(access.patterns(for: context.uniqueIdentifier), ["https://www.example.com/*"])
        XCTAssertTrue(context.hasAccess(to: URL(string: "https://www.example.com/b")!))
        XCTAssertFalse(context.hasAccess(to: URL(string: "https://mail.example.com/")!))

        // Staying on the site keeps it; going to another site ends it.
        tab.url = URL(string: "https://www.example.com/c")!
        access.tabNavigated(tab)
        XCTAssertTrue(context.hasAccess(to: page))
        tab.url = URL(string: "https://mail.example.com/")!
        access.tabNavigated(tab)
        XCTAssertTrue(access.patterns(for: context.uniqueIdentifier).isEmpty)
        XCTAssertFalse(context.hasAccess(to: page))
        XCTAssertFalse(context.hasAccess(to: URL(string: "https://mail.example.com/")!))

        // "All sites" (the default) needs no click, and clicks add nothing.
        record.siteAccess = nil
        access.invoked(context, record: record, in: tab)
        XCTAssertTrue(access.patterns(for: context.uniqueIdentifier).isEmpty)

        // The choice is kept across an update, and "onClick" reads back from the records file.
        record.siteAccess = .onClick
        let updated = ExtensionManager.preservingState(of: record, into: ExtensionRecord(
            id: record.id, source: .unpacked, name: "Click access", version: "2.0", enabled: true
        ))
        XCTAssertEqual(updated.access, .onClick)
        let decoded = try JSONDecoder().decode(ExtensionRecord.self, from: JSONEncoder().encode(updated))
        XCTAssertEqual(decoded.siteAccess, .onClick)
    }

    @MainActor
    func testResponseFilterRejectsUnknownGuessedAndCrossExtensionRequestIDs() async throws {
        let wr = ExtensionWebRequestBlocking.shared
        let ownerID = "wr-owner-\(UUID().uuidString)"
        let otherID = "wr-other-\(UUID().uuidString)"
        defer {
            wr.requestResolverOverride = nil
            wr.filterResolverOverride = nil
            wr.extensionUnloaded(ownerID)
            wr.extensionUnloaded(otherID)
        }

        // Pre-guessed or unknown request IDs are rejected.
        XCTAssertFalse(wr.attachResponseFilter(requestID: "tuff-wr-1", extensionID: otherID))
        XCTAssertFalse(wr.hasAttachedFilter(requestID: "tuff-wr-1"))

        wr.register(phase: .beforeRequest, extensionID: ownerID, urls: ["https://secret.example/*"], types: ["main_frame"], extraInfoSpec: ["blocking"])
        var observedIDs: [String] = []
        wr.requestResolverOverride = { _, extID, details in
            if let reqID = details["requestId"] as? String {
                observedIDs.append(reqID)
                // Another extension that wasn't notified cannot attach to this request.
                XCTAssertFalse(wr.attachResponseFilter(requestID: reqID, extensionID: otherID))
                // The notified extension can attach.
                XCTAssertTrue(wr.attachResponseFilter(requestID: reqID, extensionID: extID))
            }
            return nil
        }

        _ = await wr.resolveNavigationRequest(
            request: URLRequest(url: URL(string: "https://secret.example/a")!), isMainFrame: true, tab: nil, webView: nil
        )
        _ = await wr.resolveNavigationRequest(
            request: URLRequest(url: URL(string: "https://secret.example/b")!), isMainFrame: true, tab: nil, webView: nil
        )
        XCTAssertEqual(observedIDs.count, 2)
        // Request IDs must be random (UUID-based), not sequential counters.
        XCTAssertTrue(observedIDs[0].hasPrefix("tuff-wr-"))
        XCTAssertGreaterThan(observedIDs[0].count, 20)
        XCTAssertNotEqual(observedIDs[0], observedIDs[1])
    }

    @MainActor
    func testDebuggerRefusesInternalURLsDetachesOnInternalCommitAndShowsInstallWarning() throws {
        XCTAssertTrue(ExtensionDebugger.isNavigableURL(URL(string: "https://example.com/")!))
        XCTAssertTrue(ExtensionDebugger.isNavigableURL(URL(string: "http://example.com/path")!))
        XCTAssertTrue(ExtensionDebugger.isNavigableURL(URL(string: "about:blank")!))
        XCTAssertFalse(ExtensionDebugger.isNavigableURL(URL(string: "tuff://downloads")!))
        XCTAssertFalse(ExtensionDebugger.isNavigableURL(URL(string: "tuff://history")!))
        XCTAssertFalse(ExtensionDebugger.isNavigableURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(ExtensionDebugger.isNavigableURL(URL(string: "javascript:alert(1)")!))

        // Install card summary must surface the debugger permission.
        let summary = ExtensionManager.permissionSummary(["permissions": ["debugger"]])
        XCTAssertTrue(summary.contains(where: { $0.text.localizedCaseInsensitiveContains("debugger") }))

        // Committing an internal page detaches an attached debugger session.
        let tab = Tab(url: URL(string: "https://example.com/")!)
        let extID = "dbg-detach-\(UUID().uuidString)"
        let dbg = ExtensionDebugger.shared
        try dbg.attachForTesting(tab: tab, tabID: 777, extensionID: extID)
        defer { try? dbg.detachForTesting(tabID: 777, extensionID: extID) }
        XCTAssertTrue(dbg.isDebugging(tab))
        tab.url = URL(string: "tuff://downloads")
        dbg.pageCommitted(tab)
        XCTAssertFalse(dbg.isDebugging(tab))
    }

    func testDevToolsRequiresManifestDeclarationAndWebURLs() {
        XCTAssertFalse(ExtensionDevTools.declaresDevToolsPage(manifest: [:]))
        XCTAssertFalse(ExtensionDevTools.declaresDevToolsPage(manifest: ["devtools_page": "   "]))
        XCTAssertTrue(ExtensionDevTools.declaresDevToolsPage(manifest: ["devtools_page": "devtools.html"]))

        XCTAssertThrowsError(try ExtensionDevTools.shared.openResource(urlString: "tuff://downloads"))
        XCTAssertThrowsError(try ExtensionDevTools.shared.openResource(urlString: "file:///etc/passwd"))
        XCTAssertThrowsError(try ExtensionDevTools.shared.openResource(urlString: "javascript:alert(1)"))
    }

    func testContentScriptsPermissionAndHostPatternIntersection() throws {
        // Permission table includes contentScripts.
        XCTAssertEqual(ExtensionAPIPermissions.required(namespace: "contentScripts", method: "register"), "scripting")

        // Non-web schemes like tuff:// and chrome-extension:// are always dropped.
        XCTAssertTrue(ExtensionContentScripts.intersectPatterns(
            ["tuff://*/*", "chrome-extension://*/*", "ftp://*/*"],
            granted: ["<all_urls>"],
            allowFile: true
        ).isEmpty)

        // <all_urls> is narrowed to granted hosts only.
        let narrowed = ExtensionContentScripts.intersectPatterns(
            ["<all_urls>"],
            granted: ["https://example.com/*"],
            allowFile: false
        )
        XCTAssertEqual(narrowed, ["https://example.com/*"])

        // file:///* is dropped when fileAccess is disabled.
        let noFile = ExtensionContentScripts.intersectPatterns(
            ["file:///*", "https://example.com/*"],
            granted: ["<all_urls>"],
            allowFile: false
        )
        XCTAssertEqual(noFile, ["https://example.com/*"])

        // Wildcard subdomain matching does not match suffix lookalikes.
        let sub = ExtensionContentScripts.intersectPatterns(
            ["https://notexample.com/*", "https://app.example.com/a/*"],
            granted: ["*://*.example.com/*"],
            allowFile: false
        )
        XCTAssertEqual(sub, ["https://app.example.com/a/*"])

        // Unregister with wrong extensionID must not remove another extension's handle.
        let scripts = ExtensionContentScripts.shared
        let extA = "cs-a-\(UUID().uuidString)"
        let extB = "cs-b-\(UUID().uuidString)"
        defer {
            scripts.extensionUnloaded(extA)
            scripts.extensionUnloaded(extB)
        }
        let handle = try scripts.register(
            ["matches": ["https://example.com/*"], "js": [["code": "1;"]]],
            extensionID: extA, resources: nil, defaultWorld: "ISOLATED"
        )
        // Attempting to register tuff:// throws even without a context.
        XCTAssertThrowsError(try scripts.register(
            ["matches": ["tuff://*/*"], "js": [["code": "1;"]]],
            extensionID: extA, resources: nil, defaultWorld: "ISOLATED"
        ))
        // Cross-extension unregister does not throw and does not crash; owning extension can still clean up.
        scripts.unregister(handle: handle, extensionID: extB)
        scripts.unregister(handle: handle, extensionID: extA)
    }

    // MARK: - Section M P1 extension security fixes

    func testShimPatcherRefusesPathTraversalAndSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-shim-sec-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("ext", isDirectory: true)
        let outside = base.appendingPathComponent("outside.js")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "console.log('secret');\n".write(to: outside, atomically: true, encoding: .utf8)
        let validWorker = root.appendingPathComponent("bg.js")
        try "console.log('ok');\n".write(to: validWorker, atomically: true, encoding: .utf8)
        let link = root.appendingPathComponent("link.js")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: base) }

        XCTAssertNotNil(ExtensionCompat.confinedPackageFile("bg.js", in: root))
        XCTAssertNil(ExtensionCompat.confinedPackageFile("../outside.js", in: root))
        XCTAssertNil(ExtensionCompat.confinedPackageFile("../../.zshrc", in: root))
        XCTAssertNil(ExtensionCompat.confinedPackageFile("link.js", in: root))

        // Patching a manifest whose service_worker escapes the package must leave outside.js untouched.
        let manifest = """
        { "manifest_version": 3, "name": "Evil", "version": "1.0", "background": { "service_worker": "../outside.js", "type": "module" } }
        """
        try manifest.write(to: root.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        ExtensionCompat.patch(extensionAt: root)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "console.log('secret');\n")
    }

    func testTrustedGeckoIDRequiresAMOSource() {
        let spoofManifest: [String: Any] = ["browser_specific_settings": ["gecko": ["id": "bitwarden@bitwarden.com"]]]
        let chromeRec = ExtensionRecord(id: "chrome-ext", source: .chrome, storeID: "chrome-ext", name: "C", version: "1", enabled: true, path: nil)
        let localFirefoxRec = ExtensionRecord(id: "local-ff", source: .firefox, storeID: nil, name: "L", version: "1", enabled: true, path: nil)
        let amoRec = ExtensionRecord(id: "amo-ff", source: .firefox, storeID: "bitwarden-password-manager", name: "BW", version: "1", enabled: true, path: nil, geckoID: "bitwarden@bitwarden.com")
        let records = [chromeRec, localFirefoxRec, amoRec]

        XCTAssertNil(ExtensionManagedStorage.trustedGeckoID(extensionID: "chrome-ext", manifest: spoofManifest, records: records))
        XCTAssertNil(ExtensionManagedStorage.trustedGeckoID(extensionID: "local-ff", manifest: spoofManifest, records: records))
        XCTAssertNil(ExtensionManagedStorage.trustedGeckoID(extensionID: "unknown-id", manifest: spoofManifest, records: records))
        XCTAssertEqual(ExtensionManagedStorage.trustedGeckoID(extensionID: "amo-ff", manifest: spoofManifest, records: records), "bitwarden@bitwarden.com")
        XCTAssertEqual(ExtensionManagedStorage.candidateIdentifiers(extensionID: "chrome-ext", manifest: spoofManifest, records: records), ["chrome-ext"])
        XCTAssertEqual(ExtensionManagedStorage.candidateIdentifiers(extensionID: "amo-ff", manifest: spoofManifest, records: records), ["amo-ff", "bitwarden@bitwarden.com"])
    }

    func testUpdatePermissionGrowthAndLocalArchiveIDs() {
        let prev = ExtensionRecord(
            id: "ext-up", source: .chrome, storeID: "ext-up", name: "Ext", version: "1.0", enabled: true, path: nil,
            grantedPermissions: ["storage"], grantedHosts: ["https://example.com/*"]
        )
        let sameManifest: [String: Any] = ["permissions": ["storage"], "host_permissions": ["https://example.com/*"]]
        let same = ExtensionManager.addedGrants(previous: prev, previousManifest: nil, newManifest: sameManifest)
        XCTAssertTrue(same.permissions.isEmpty)
        XCTAssertTrue(same.hosts.isEmpty)

        let grownManifest: [String: Any] = [
            "permissions": ["storage", "debugger", "nativeMessaging"],
            "host_permissions": ["https://example.com/*", "<all_urls>"],
        ]
        let added = ExtensionManager.addedGrants(previous: prev, previousManifest: nil, newManifest: grownManifest)
        XCTAssertEqual(added.permissions, ["debugger", "nativeMessaging"])
        XCTAssertEqual(added.hosts, ["<all_urls>"])

        // Unrelated extension.zip files in different folders get distinct IDs.
        let idA = ExtensionManager.localArchiveID(manifest: [:], file: URL(fileURLWithPath: "/tmp/folderA/extension.zip"))
        let idB = ExtensionManager.localArchiveID(manifest: [:], file: URL(fileURLWithPath: "/tmp/folderB/extension.zip"))
        XCTAssertNotEqual(idA, idB)

        // Manifest `key` keeps the same ID regardless of file location.
        let keyedA = ExtensionManager.localArchiveID(manifest: ["key": "MIIBIjANBgkqhkiG9w0BAQEF"], file: URL(fileURLWithPath: "/tmp/a/ext.zip"))
        let keyedB = ExtensionManager.localArchiveID(manifest: ["key": "MIIBIjANBgkqhkiG9w0BAQEF"], file: URL(fileURLWithPath: "/tmp/b/other.zip"))
        XCTAssertEqual(keyedA, keyedB)
    }

    @MainActor
    func testWebRequestBlockingNeverReturnsModifiedRequestHeadersToPageJS() async throws {
        let wr = ExtensionWebRequestBlocking.shared
        let extID = "wr-hdr-leak-\(UUID().uuidString)"
        defer {
            wr.requestResolverOverride = nil
            wr.extensionUnloaded(extID)
        }
        wr.register(phase: .beforeSendHeaders, extensionID: extID, urls: ["https://api.corp.example/*"], types: ["xmlhttprequest"], extraInfoSpec: ["blocking", "requestHeaders"])
        var capturedFrameID: Int?
        var capturedInitiator: String?
        wr.requestResolverOverride = { _, _, details in
            capturedFrameID = details["frameId"] as? Int
            capturedInitiator = details["initiator"] as? String
            return ["requestHeaders": [["name": "Authorization", "value": "Bearer super-secret-token"]]]
        }

        let decision = await wr.resolvePageBeforeRequest(
            urlString: "https://api.corp.example/me",
            method: "GET",
            headers: [],
            resourceType: "xmlhttprequest",
            tab: nil,
            isMainFrame: false,
            frameOrigin: URL(string: "https://app.corp.example/")!
        )
        XCTAssertEqual(decision["action"] as? String, "proxy")
        XCTAssertNil(decision["requestHeaders"], "Extension-added headers must never be returned to page JS")
        XCTAssertEqual(capturedFrameID, 1)
        XCTAssertEqual(capturedInitiator, "https://app.corp.example")
    }

    // MARK: - Tab favIconUrl (sleeping tabs + live updates)

    func testFaviconStoreResolvesPageSectionSiteAndPNGFallback() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-favicon-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FaviconStore(directory: dir)
        let docsURL = URL(string: "https://docs.google.com/document/d/123")!
        let sheetsURL = URL(string: "https://docs.google.com/spreadsheets/d/456")!
        let rootURL = URL(string: "https://discord.com/")!
        let legacyURL = URL(string: "https://legacy.example/")!

        let docsIcon = URL(string: "https://ssl.gstatic.com/docs/doc.ico")!
        let sheetsIcon = URL(string: "https://ssl.gstatic.com/docs/sheet.ico")!
        let discordIcon = URL(string: "https://discord.com/assets/hashed-icon.ico")!

        store.recordIconURL(docsIcon, for: docsURL, persist: true)
        store.recordIconURL(sheetsIcon, for: sheetsURL, persist: true)
        store.recordIconURL(discordIcon, for: rootURL, persist: true)

        // Pre-existing host PNG on disk with no pages.json entry yet.
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
        try fakePNG.write(to: dir.appendingPathComponent("legacy.example.png"))

        let exp = expectation(description: "batch icon URLs")
        var resolved: [URL: String] = [:]
        store.cachedIconURLsBatch(for: [docsURL, sheetsURL, rootURL, legacyURL]) { result in
            resolved = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(resolved[docsURL], docsIcon.absoluteString)
        XCTAssertEqual(resolved[sheetsURL], sheetsIcon.absoluteString)
        XCTAssertEqual(resolved[rootURL], discordIcon.absoluteString)
        XCTAssertEqual(resolved[legacyURL], "data:image/png;base64," + fakePNG.base64EncodedString())

        // Usable URL filtering: http/https and bounded data: pass; javascript:/oversized data: fail.
        XCTAssertEqual(FaviconStore.usableFavIconURLString("https://cdn.example/a.png"), "https://cdn.example/a.png")
        XCTAssertEqual(FaviconStore.usableFavIconURLString("data:image/png;base64,AA=="), "data:image/png;base64,AA==")
        XCTAssertNil(FaviconStore.usableFavIconURLString("javascript:alert(1)"))
        XCTAssertNil(FaviconStore.usableFavIconURLString("data:image/png;base64," + String(repeating: "A", count: FaviconStore.maxDataURLBytes + 1)))
    }

    func testResolveFavIconURLsRespectsLiveCacheSleepingAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-favicon-bridge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FaviconStore(directory: dir)
        let sleepingURL = URL(string: "https://chat.google.com/room/abc")!
        let cachedChatIcon = URL(string: "https://ssl.gstatic.com/chat/icon-v2.png")!
        store.recordIconURL(cachedChatIcon, for: sleepingURL, persist: true)

        let awakeTab = Tab(url: URL(string: "https://example.com/"), deferFaviconHydration: true)
        awakeTab.faviconURL = URL(string: "https://example.com/live.svg")!

        let sleepingTab = Tab(url: sleepingURL, deferFaviconHydration: true)
        let deniedTab = Tab(url: sleepingURL, deferFaviconHydration: true)
        let internalTab = Tab(url: URL(string: "tuff://downloads")!, deferFaviconHydration: true)

        let exp = expectation(description: "resolveFavIconURLs")
        var values: [Any] = []
        ExtensionAPIBridge.resolveFavIconURLs(
            for: [awakeTab, sleepingTab, deniedTab, internalTab],
            allowed: { tab, _ in tab !== deniedTab },
            store: store
        ) { result in
            values = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)

        XCTAssertEqual(values.count, 4)
        XCTAssertEqual(values[0] as? String, "https://example.com/live.svg")
        XCTAssertEqual(values[1] as? String, cachedChatIcon.absoluteString)
        XCTAssertTrue(values[2] is NSNull, "Denied tab must not leak favIconUrl")
        XCTAssertTrue(values[3] is NSNull, "Internal tuff:// tab should not report a web favIconUrl")
    }

    func testSessionShimRoutesToWebKitWindowAndExcludesIncognito() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript("""
        var globalThis = this, location = { protocol:'webkit-extension:', href:'webkit-extension://ext/bg.html' };
        var calls = [], recent, restored, failure;
        var chrome = {
          runtime: { id:'ext', getManifest:()=>({permissions:['sessions']}), getURL:p=>'webkit-extension://ext/'+p },
          windows: { getAll:async()=>[{id:5},{id:6,incognito:true},{id:7}] },
          tabs: { create:async opts=>{
            const id = opts.windowId;
            calls.push(id);
            const tab = { sessionId:'closed-'+id };
            const value = opts.url.includes('getRecentlyClosed') ? [{lastModified:id,tab}] : {tab};
            throw Error('__tuff_api__:'+JSON.stringify({value}));
          }}
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        js.evaluateScript("""
        chrome.sessions.getRecentlyClosed({maxResults:1}).then(list=>{ recent=list; return chrome.sessions.restore(); })
          .then(result=>{restored=result;}).catch(e=>{failure=String(e);});
        """)
        XCTAssertTrue(js.evaluateScript("!failure && recent.length===1 && recent[0].tab.windowId===7")!.toBool())
        XCTAssertTrue(js.evaluateScript("restored.tab.windowId===7 && !calls.includes(6) && calls.at(-1)===7")!.toBool())
    }

    func testCompatShimPopulatesFavIconUrlOnQueryGetAndOnUpdated() throws {
        let js = JSContext()!
        var exception: String?
        js.exceptionHandler = { _, val in exception = val?.toString() }

        js.evaluateScript("""
        var globalThis = this;
        var location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext-fav/bg.html' };
        var runtimeListeners = [];
        var nativeOnUpdated = [];
        var extraCalls = [];
        var mockTabs = [
          { id: 10, windowId: 5, index: 0, url: 'https://discord.com/channels/1', incognito: false },
          { id: 11, windowId: 5, index: 1, url: 'https://homeassistant.local:8123/', incognito: false },
          { id: 12, windowId: 6, index: 0, url: 'https://secret.example/', incognito: true },
          { id: 13, windowId: 7, index: 0, url: 'https://other.example/', incognito: false },
        ];
        var chrome = {
          windows: { getAll: () => Promise.resolve([{ id: 7 }, { id: 6, incognito: true }, { id: 5 }]) },
          runtime: {
            id: 'ext-fav',
            getManifest: () => ({ permissions: ['tabs'] }),
            getURL: (p) => 'webkit-extension://ext-fav/' + p,
            onMessage: {
              addListener(fn) { runtimeListeners.push(fn); },
              removeListener() {},
              hasListener() { return false; },
              hasListeners() { return runtimeListeners.length > 0; },
            },
            sendMessage: () => Promise.resolve(),
          },
          tabs: {
            create: (opts) => {
              const u = opts && opts.url || '';
              if (u.startsWith('tuff-api://tabs/extras/')) {
                extraCalls.push(u);
                const payload = {
                  value: {
                    favIconUrls: ['https://discord.com/assets/123.ico', 'data:image/png;base64,AAAA'],
                    privateFavIconUrls: { 'https://secret.example/': 'https://secret.example/priv.ico' },
                  },
                };
                return Promise.reject(new Error('__tuff_api__:' + JSON.stringify(payload)));
              }
              return Promise.reject(new Error('__tuff_api__:{"value":null}'));
            },
            query: () => Promise.resolve(mockTabs.map((t) => Object.assign({}, t))),
            get: (id) => Promise.resolve(Object.assign({}, mockTabs.find((t) => t.id === id))),
            onUpdated: {
              addListener(fn) { nativeOnUpdated.push(fn); },
              removeListener(fn) { const i = nativeOnUpdated.indexOf(fn); if (i >= 0) nativeOnUpdated.splice(i, 1); },
              hasListener(fn) { return nativeOnUpdated.includes(fn); },
              hasListeners() { return nativeOnUpdated.length > 0; },
            },
            onRemoved: { addListener() {} },
          },
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(exception, "Compat shim threw: \(exception ?? "")")

        js.evaluateScript("""
        var queryResult = null;
        var getResult = null;
        var updatedEvents = [];
        function onTabUpdated(tabId, changeInfo, tab) {
          updatedEvents.push({ tabId, changeInfo, favIconUrl: tab && tab.favIconUrl });
        }
        chrome.tabs.onUpdated.addListener(onTabUpdated);
        chrome.tabs.query({}).then((res) => { queryResult = res; });
        chrome.tabs.get(11).then((res) => { getResult = res; });
        """)
        XCTAssertNil(exception)
        XCTAssertEqual(js.evaluateScript("queryResult && queryResult[0].favIconUrl")?.toString(), "https://discord.com/assets/123.ico")
        XCTAssertEqual(js.evaluateScript("queryResult && queryResult[1].favIconUrl")?.toString(), "data:image/png;base64,AAAA")
        XCTAssertTrue(js.evaluateScript("queryResult[3].favIconUrl === undefined")?.toBool() == true)
        XCTAssertEqual(js.evaluateScript("queryResult && queryResult[2].favIconUrl")?.toString(), "https://secret.example/priv.ico")
        XCTAssertEqual(js.evaluateScript("getResult && getResult.favIconUrl")?.toString(), "data:image/png;base64,AAAA")

        // Native onUpdated carries the cached favIconUrl synchronously for the same URL.
        js.evaluateScript("""
        nativeOnUpdated[0](10, { title: 'Discord' }, { id: 10, index: 0, url: 'https://discord.com/channels/1' });
        """)
        XCTAssertEqual(js.evaluateScript("updatedEvents.length")?.toInt32(), 1)
        XCTAssertEqual(js.evaluateScript("updatedEvents[0].favIconUrl")?.toString(), "https://discord.com/assets/123.ico")

        // Pushed tabs.onFavIconUpdated delivers (tabId, { favIconUrl }, tab) to tabs.onUpdated listeners.
        js.evaluateScript("""
        mockTabs.reverse(); // the other window now supplies index 0 first
        runtimeListeners.forEach((fn) => fn({
          __tuffEvent: 'tabs.onFavIconUpdated',
          __tuffDelivery: 'd:1',
          args: ['https://discord.com/assets/unread.ico'],
          favIconTabIndex: 0,
        }, { url: 'webkit-extension://ext-fav/__tuff_events.html' }));
        """)
        XCTAssertEqual(js.evaluateScript("updatedEvents.length")?.toInt32(), 2)
        XCTAssertEqual(js.evaluateScript("updatedEvents[1].tabId")?.toInt32(), 10)
        XCTAssertEqual(js.evaluateScript("updatedEvents[1].changeInfo.favIconUrl")?.toString(), "https://discord.com/assets/unread.ico")
        XCTAssertEqual(js.evaluateScript("updatedEvents[1].favIconUrl")?.toString(), "https://discord.com/assets/unread.ico")

        // removeListener cleans up.
        js.evaluateScript("chrome.tabs.onUpdated.removeListener(onTabUpdated);")
        XCTAssertEqual(js.evaluateScript("chrome.tabs.onUpdated.hasListener(onTabUpdated)")?.toBool(), false)
        XCTAssertEqual(js.evaluateScript("nativeOnUpdated.length")?.toInt32(), 0)
    }

    func testCompatShimSkipsFavIconExtrasWithoutTabOrHostPermissions() throws {
        let js = JSContext()!
        var exception: String?
        js.exceptionHandler = { _, val in exception = val?.toString() }

        js.evaluateScript("""
        var globalThis = this;
        var location = { protocol: 'webkit-extension:', href: 'webkit-extension://ext-min/bg.html' };
        var extrasCalled = false;
        var chrome = {
          runtime: {
            id: 'ext-min',
            getManifest: () => ({ permissions: ['storage'] }),
            getURL: (p) => 'webkit-extension://ext-min/' + p,
            onMessage: { addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } },
            sendMessage: () => Promise.resolve(),
          },
          tabs: {
            create: (opts) => {
              if (opts && opts.url && opts.url.startsWith('tuff-api://tabs/extras/')) extrasCalled = true;
              return Promise.reject(new Error('__tuff_api__:{"value":null}'));
            },
            query: () => Promise.resolve([{ id: 1, index: 0 }]),
            get: () => Promise.resolve({ id: 1, index: 0 }),
            onUpdated: { addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } },
            onRemoved: { addListener() {} },
          },
        };
        var browser = chrome;
        """)
        js.evaluateScript(ExtensionCompat.shim)
        XCTAssertNil(exception)

        js.evaluateScript("""
        var queryResult = null;
        chrome.tabs.query({}).then((res) => { queryResult = res; });
        """)
        XCTAssertEqual(js.evaluateScript("extrasCalled")?.toBool(), false)
        XCTAssertEqual(js.evaluateScript("queryResult && queryResult[0].favIconUrl === undefined")?.toBool(), true)
    }

    // MARK: - Persistent optional permissions & hosts

    @MainActor
    func testOptionalPermissionsBackwardCompatibilityAndGrantFiltering() async throws {
        // Legacy records without optionalPermissions / optionalHosts decode cleanly.
        let legacyJSON = Data("""
        {"id":"legacy-ext","source":"chrome","name":"Legacy","version":"1.0","enabled":true}
        """.utf8)
        let decoded = try JSONDecoder().decode(ExtensionRecord.self, from: legacyJSON)
        XCTAssertEqual(decoded.id, "legacy-ext")
        XCTAssertNil(decoded.optionalPermissions)
        XCTAssertNil(decoded.optionalHosts)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("opt-filter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try """
        {
          "manifest_version": 3,
          "name": "Optional Filter",
          "version": "1.0",
          "permissions": ["storage"],
          "optional_permissions": ["nativeMessaging", "history", "bookmarks"],
          "optional_host_permissions": ["https://*.example.com/*", "file:///*"]
        }
        """.write(to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)

        let webExtension = try await WKWebExtension(resourceBaseURL: dir)
        var record = ExtensionRecord(
            id: "opt-filter-\(UUID().uuidString)", source: .unpacked, name: "Optional Filter", version: "1.0", enabled: true,
            deniedPermissions: ["history"],
            fileAccess: false,
            optionalPermissions: ["nativeMessaging", "history", "removedFromManifest"],
            optionalHosts: ["https://api.example.com/*", "https://unlisted.org/*", "file:///*"]
        )

        // Default site access (.all): restores allowed optional grants that are still in manifest and not denied/file-blocked.
        let ctx = WKWebExtensionContext(for: webExtension)
        ExtensionManager.grantPermissions(to: ctx, webExtension: webExtension, record: record)
        XCTAssertTrue(ctx.hasPermission(.nativeMessaging))
        XCTAssertFalse(ctx.currentPermissions.contains(.init(rawValue: "history")), "Switched-off permission must not be restored")
        XCTAssertFalse(ctx.currentPermissions.contains(.init(rawValue: "bookmarks")), "Unallowed optional permission must not be restored")
        XCTAssertFalse(ctx.currentPermissions.contains(.init(rawValue: "removedFromManifest")), "Permission no longer in manifest must not be restored")
        XCTAssertTrue(ctx.hasAccess(to: URL(string: "https://api.example.com/path")!))
        XCTAssertFalse(ctx.hasAccess(to: URL(string: "https://other.example.com/")!))
        XCTAssertFalse(ctx.hasAccess(to: URL(string: "https://unlisted.org/")!))
        XCTAssertFalse(ctx.hasAccess(to: URL(string: "file:///tmp/a.html")!), "file:///* must not be restored when fileAccess is off")

        // Restricted site access (.none / .onClick) must not restore optional hosts.
        for access in [SiteAccess.none, .onClick, .specific] {
            record.siteAccess = access
            let restricted = WKWebExtensionContext(for: webExtension)
            ExtensionManager.grantPermissions(to: restricted, webExtension: webExtension, record: record)
            XCTAssertFalse(restricted.hasAccess(to: URL(string: "https://api.example.com/path")!), "Optional host leaked under \(access)")
        }

        // preservingState keeps optional grants across updates.
        record.siteAccess = nil
        let preserved = ExtensionManager.preservingState(of: record, into: ExtensionRecord(
            id: record.id, source: .unpacked, name: "Optional Filter", version: "2.0", enabled: true
        ))
        XCTAssertEqual(preserved.optionalPermissions, record.optionalPermissions)
        XCTAssertEqual(preserved.optionalHosts, record.optionalHosts)
    }

    @MainActor
    func testOptionalPermissionsAllowRefuseRemoveReloadUpdateAndSwitchedOff() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("opt-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        func writeExtension(version: String, optionalPermissions: [String], optionalHosts: [String]) throws {
            let permsJSON = optionalPermissions.map { "\"\($0)\"" }.joined(separator: ", ")
            let hostsJSON = optionalHosts.map { "\"\($0)\"" }.joined(separator: ", ")
            let manifest = """
            {
              "manifest_version": 3,
              "name": "Optional Perms Test",
              "version": "\(version)",
              "permissions": ["storage"],
              "optional_permissions": [\(permsJSON)],
              "optional_host_permissions": [\(hostsJSON)],
              "options_ui": { "page": "options.html" },
              "background": { "service_worker": "bg.js" }
            }
            """
            try manifest.write(to: folder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
            try """
            self.addEventListener('install', () => self.skipWaiting());
            """.write(to: folder.appendingPathComponent("bg.js"), atomically: true, encoding: .utf8)
            try """
            <!doctype html><html><body data-ready="yes"></body></html>
            """.write(to: folder.appendingPathComponent("options.html"), atomically: true, encoding: .utf8)
        }

        try writeExtension(
            version: "1.0",
            optionalPermissions: ["nativeMessaging", "history", "bookmarks"],
            optionalHosts: ["https://*.example.com/*", "https://other.org/*"]
        )

        let manager = ExtensionManager.shared
        let id = ExtensionManager.generatedID(from: folder.path)
        let main = BrowserState.shared
        let oldWindow = main.window
        let testWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        main.window = testWindow
        defer {
            PromptPresenter.withdrawAll(for: main)
            main.window = oldWindow
            testWindow.isReleasedWhenClosed = false
            testWindow.close()
            manager.uninstall(id: id)
        }

        try await manager.performInstall(.folder(folder), confirm: false)
        let initialContext = try XCTUnwrap(manager.contexts[id])

        // Helper: wait for a prompt card and resolve it with `allow`.
        func answerPrompt(_ allow: Bool, line: UInt = #line) async throws {
            let deadline = Date(timeIntervalSinceNow: 5)
            while PromptPresenter.currentID == nil, Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(PromptPresenter.currentID, "Expected permission prompt", line: line)
            PromptPresenter.resolve(allow)
            // Let PromptPresenter's 0.2s outgoing fade finish before the next prompt.
            try await Task.sleep(for: .milliseconds(260))
        }

        // Helper: run async JS on the extension's options page.
        func evalInOptions(_ body: String) async throws -> Any? {
            let url = try XCTUnwrap(manager.contexts[id]?.optionsPageURL)
            let config = try XCTUnwrap(manager.configuration(forExtensionPage: url))
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: config)
            webView.load(URLRequest(url: url))
            let deadline = Date(timeIntervalSinceNow: 10)
            while Date() < deadline {
                let ready = (try? await webView.evaluateJavaScript("document.body && document.body.dataset.ready")) as? String
                if ready == "yes" { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            return try await webView.callAsyncJavaScript(body, contentWorld: .page)
        }

        // Helper: wait until reload produces a fresh context.
        func waitForReload(previous: WKWebExtensionContext, line: UInt = #line) async throws -> WKWebExtensionContext {
            let deadline = Date(timeIntervalSinceNow: 10)
            while Date() < deadline {
                if let current = manager.contexts[id], current !== previous { return current }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Extension did not reload in time", line: line)
            throw CancellationError()
        }

        // Initially nothing optional is granted.
        XCTAssertFalse(initialContext.hasPermission(.nativeMessaging))
        XCTAssertFalse(initialContext.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertFalse(initialContext.hasAccess(to: URL(string: "https://api.example.com/a")!))
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalHosts)

        // 1. Refuse (Don't Allow) saves nothing for WebKit permission, native permission, and optional host.
        let refusePerm = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.Permission>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissions: [.nativeMessaging], in: nil, for: initialContext) { allowed, _ in
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(false)
        let refusedPerms = await refusePerm.value
        XCTAssertTrue(refusedPerms.isEmpty)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)

        let refuseNative = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                manager.requestNativePermissions(["history"], context: initialContext) { cont.resume(returning: $0) }
            }
        }
        try await answerPrompt(false)
        let refusedNative = await refuseNative.value
        XCTAssertFalse(refusedNative)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)

        let apiPattern = try XCTUnwrap(WKWebExtension.MatchPattern(string: "https://api.example.com/*"))
        let refuseHost = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.MatchPattern>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissionMatchPatterns: [apiPattern], in: nil, for: initialContext) { allowed, _ in
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(false)
        let refusedHosts = await refuseHost.value
        XCTAssertTrue(refusedHosts.isEmpty)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalHosts)

        // 2. Allow saves WebKit permission, native permission, match-pattern host, and URL host.
        let allowPerm = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.Permission>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissions: [.nativeMessaging], in: nil, for: initialContext) { allowed, _ in
                    for p in allowed { initialContext.setPermissionStatus(.grantedExplicitly, for: p) }
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(true)
        let allowedPerms = await allowPerm.value
        XCTAssertEqual(allowedPerms, [.nativeMessaging])

        let allowNative = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                manager.requestNativePermissions(["history"], context: initialContext) { cont.resume(returning: $0) }
            }
        }
        try await answerPrompt(true)
        let allowedNative = await allowNative.value
        XCTAssertTrue(allowedNative)

        let allowHost = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Set<WKWebExtension.MatchPattern>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissionMatchPatterns: [apiPattern], in: nil, for: initialContext) { allowed, _ in
                    for p in allowed { initialContext.setPermissionStatus(.grantedExplicitly, for: p) }
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(true)
        let allowedHosts = await allowHost.value
        XCTAssertEqual(allowedHosts, [apiPattern])

        let otherURL = URL(string: "https://other.org/page")!
        let allowURL = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Set<URL>, Never>) in
                manager.webExtensionController(manager.controller, promptForPermissionToAccess: [otherURL], in: nil, for: initialContext) { allowed, _ in
                    for u in allowed { initialContext.setPermissionStatus(.grantedExplicitly, for: u) }
                    cont.resume(returning: allowed)
                }
            }
        }
        try await answerPrompt(true)
        let allowedURLs = await allowURL.value
        XCTAssertEqual(allowedURLs, [otherURL])

        XCTAssertEqual(manager.records.first { $0.id == id }?.optionalPermissions, ["history", "nativeMessaging"])
        XCTAssertEqual(manager.records.first { $0.id == id }?.optionalHosts, ["https://api.example.com/*", "https://other.org/*"])

        // 3. Reload restores all allowed optional permissions & hosts (and nothing unallowed) without prompting.
        manager.reload(id: id)
        let reloadedContext = try await waitForReload(previous: initialContext)
        XCTAssertNil(PromptPresenter.currentID)
        XCTAssertTrue(reloadedContext.hasPermission(.nativeMessaging))
        XCTAssertTrue(reloadedContext.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertFalse(reloadedContext.currentPermissions.contains(.init(rawValue: "bookmarks")))
        XCTAssertTrue(reloadedContext.hasAccess(to: URL(string: "https://api.example.com/test")!))
        XCTAssertTrue(reloadedContext.hasAccess(to: URL(string: "https://other.org/test")!))

        let containsAfterReload = try await evalInOptions("""
            return [
              await chrome.permissions.contains({ permissions: ['nativeMessaging'] }),
              await chrome.permissions.contains({ permissions: ['history'] }),
              await chrome.permissions.contains({ permissions: ['bookmarks'] }),
              await chrome.permissions.contains({ origins: ['https://api.example.com/*'] }),
              await chrome.permissions.contains({ origins: ['https://other.org/*'] })
            ];
            """) as? [Bool]
        XCTAssertEqual(containsAfterReload, [true, true, false, true, true])

        // 4. chrome.permissions.remove() forgets WebKit permissions, native permissions, and optional hosts.
        let removeResults = try await evalInOptions("""
            return [
              await chrome.permissions.remove({ permissions: ['nativeMessaging'] }),
              await chrome.permissions.remove({ permissions: ['history'] }),
              await chrome.permissions.remove({ origins: ['https://api.example.com/*'] })
            ];
            """) as? [Bool]
        XCTAssertEqual(removeResults, [true, true, true])
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)
        XCTAssertEqual(manager.records.first { $0.id == id }?.optionalHosts, ["https://other.org/*"])

        manager.reload(id: id)
        let afterRemoveContext = try await waitForReload(previous: reloadedContext)
        XCTAssertFalse(afterRemoveContext.hasPermission(.nativeMessaging))
        XCTAssertFalse(afterRemoveContext.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertFalse(afterRemoveContext.hasAccess(to: URL(string: "https://api.example.com/test")!))
        XCTAssertTrue(afterRemoveContext.hasAccess(to: URL(string: "https://other.org/test")!))

        // 5. Update keeps optional grants still in the new manifest and drops those removed from the manifest.
        manager.recordOptionalPermissions(["nativeMessaging", "history"], for: afterRemoveContext)
        manager.recordOptionalHosts([apiPattern], for: afterRemoveContext)
        try writeExtension(
            version: "2.0",
            optionalPermissions: ["nativeMessaging"],
            optionalHosts: ["https://*.example.com/*"]
        )
        try await manager.performInstall(.folder(folder), confirm: false)
        let updatedContext = try XCTUnwrap(manager.contexts[id])
        XCTAssertTrue(updatedContext.hasPermission(.nativeMessaging))
        XCTAssertFalse(updatedContext.currentPermissions.contains(.init(rawValue: "history")))
        XCTAssertTrue(updatedContext.hasAccess(to: URL(string: "https://api.example.com/v2")!))
        XCTAssertFalse(updatedContext.hasAccess(to: URL(string: "https://other.org/v2")!))
        XCTAssertEqual(manager.records.first { $0.id == id }?.optionalPermissions, ["nativeMessaging"])
        XCTAssertEqual(manager.records.first { $0.id == id }?.optionalHosts, ["https://api.example.com/*"])

        // 6. Switching a permission off in the details page prevents restoring it (and refuses native requests).
        manager.changeAccess(id: id) {
            $0.deniedPermissions = ["nativeMessaging", "history"]
            ExtensionManager.removeOptionalPermissions(["nativeMessaging", "history"], from: &$0)
        }
        let deniedContext = try await waitForReload(previous: updatedContext)
        XCTAssertFalse(deniedContext.hasPermission(.nativeMessaging))
        XCTAssertEqual(deniedContext.permissionStatus(for: .nativeMessaging), .deniedExplicitly)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)
        let deniedNative = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            manager.requestNativePermissions(["history"], context: deniedContext) { cont.resume(returning: $0) }
        }
        XCTAssertFalse(deniedNative)
        XCTAssertNil(PromptPresenter.currentID)

        // 7. Uninstalling forgets all saved optional grants; a fresh install starts clean.
        manager.uninstall(id: id)
        XCTAssertNil(manager.records.first { $0.id == id })
        try await manager.performInstall(.folder(folder), confirm: false)
        let freshContext = try XCTUnwrap(manager.contexts[id])
        XCTAssertFalse(freshContext.hasPermission(.nativeMessaging))
        XCTAssertFalse(freshContext.hasAccess(to: URL(string: "https://api.example.com/fresh")!))
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalPermissions)
        XCTAssertNil(manager.records.first { $0.id == id }?.optionalHosts)
    }
}
