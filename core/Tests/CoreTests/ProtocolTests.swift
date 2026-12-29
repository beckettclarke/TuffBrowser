import XCTest
@testable import Tuff

/// Requests as the Windows app sends them, answered as it reads them.
@MainActor
final class ProtocolTests: XCTestCase {
    private let profile = UUID().uuidString

    private func ask(_ method: String, _ params: [String: Any] = [:]) async throws -> Any {
        // Through JSON, as the pipe does it.
        let sent = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: params)) as! [String: Any]
        let answer = await CoreServer.answer(method, Params(values: sent))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(answer), method)
        if let error = answer["error"] { throw CoreError("\(error)") }
        return answer["result"]!
    }

    func testRequestLinesAcrossPipeReads() {
        let first = #"{"method":"search.resolve","params":{"text":"café 🦊"}}"#
        let last = #"{"method":"reader.script"}"#
        let input = Data("\(first)\n\n\(last)\r\nunfinished".utf8)
        let expected = [Data(first.utf8), Data(), Data("\(last)\r".utf8)]
        // From splitting every UTF-8 sequence to a single read with several lines and a partial final one.
        for size in 1...input.count {
            var lines = RequestLines()
            var received: [Data] = []
            for start in stride(from: 0, to: input.count, by: size) {
                lines.append(input[start..<min(start + size, input.count)]) { received.append($0) }
            }
            XCTAssertEqual(received, expected, "Read size \(size)")
        }
    }

    func testUnknownMethodsAndMissingParametersAreErrors() async {
        let unknown = await CoreServer.answer("no.such", Params(values: [:]))
        XCTAssertNotNil(unknown["error"])
        let missing = await CoreServer.answer("history.record", Params(values: ["url": "https://example.com"]))
        XCTAssertNotNil(missing["error"])
    }

    func testAddressesAndSearches() async throws {
        let site = try await ask("search.resolve", ["text": "example.com", "engine": "google"]) as? String
        XCTAssertEqual(site, "https://example.com")
        let search = try await ask("search.resolve", ["text": "tuff browser", "engine": "duckduckgo"]) as? String
        XCTAssertEqual(search, "https://duckduckgo.com/?q=tuff%20browser")
        let bang = try await ask("search.resolve", ["text": "!w swift", "engine": "google"]) as? String
        XCTAssertEqual(bang.flatMap(URL.init(string:))?.host?.hasSuffix("wikipedia.org"), true, bang ?? "")
    }

    func testVisitedPagesAreSuggestedAndCompleted() async throws {
        for _ in 0..<3 {
            _ = try await ask("history.record", ["url": "https://www.tuff-suggestions.example/page", "title": "A page to find", "profile": profile])
        }
        let found = try await ask("search.suggest", ["text": "page to f", "engine": "google", "profile": profile]) as! [String: Any]
        let items = found["items"] as! [[String: Any]]
        XCTAssertEqual(items.first?["kind"] as? String, "search")
        XCTAssertTrue(items.contains { $0["url"] as? String == "https://www.tuff-suggestions.example/page" }, "\(items)")
        let typed = try await ask("search.suggest", ["text": "tuff-sugg", "engine": "google", "profile": profile]) as! [String: Any]
        XCTAssertEqual(typed["completion"] as? String, "tuff-suggestions.example")
        // Another profile's history stays its own.
        let other = try await ask("search.suggest", ["text": "page to f", "engine": "google", "profile": UUID().uuidString]) as! [String: Any]
        XCTAssertEqual((other["items"] as! [[String: Any]]).count, 1)
        _ = try await ask("history.clear", ["profile": profile])
    }

    func testSumsAreAnswered() async throws {
        let found = try await ask("search.suggest", ["text": "12*7.5", "engine": "google", "profile": profile]) as! [String: Any]
        XCTAssertEqual((found["items"] as? [[String: Any]])?.first?["value"] as? String, "90")
    }

    func testPasswordsOnlyFillTheirOwnSite() async throws {
        let saved = try await ask("passwords.save", ["origin": "https://login.example.com", "username": "me", "password": "s3cret"]) as! [String: Any]
        defer { PasswordStore.shared.remove(UUID(uuidString: saved["id"] as! String)!) }
        XCTAssertNil(saved["password"])
        let filled = try await ask("passwords.fill", ["id": saved["id"]!, "origin": "https://login.example.com"]) as! [String: Any]
        XCTAssertEqual(filled["password"] as? String, "s3cret")
        do {
            _ = try await ask("passwords.fill", ["id": saved["id"]!, "origin": "https://evil.example"])
            XCTFail("It was filled into another site")
        } catch {}
    }

    func testSidebarSurvivesThePipe() throws {
        let tab = SidebarSnapshot.Tab(id: UUID(), url: "https://example.com", title: "Example", customTitle: "Mine")
        let inner = SidebarSnapshot.Folder(id: UUID(), name: "Inner", icon: "star.fill", color: "blue", items: [.tab(tab)])
        let profile = SidebarSnapshot.Profile(id: UUID(), name: "Me", icon: "person", favorites: [tab])
        let sidebar = SidebarSnapshot(profiles: [profile], spaces: [
            .init(id: UUID(), name: "Home", icon: "house.fill", colorHex: "#111827", profile: profile.id,
                  pinned: [.folder(.init(id: UUID(), name: "Outer", items: [.folder(inner), .tab(tab)]))], tabs: [tab]),
        ])
        let sent = try JSONSerialization.data(withJSONObject: SidebarJSON.object(sidebar))
        XCTAssertEqual(SidebarJSON.snapshot(try JSONSerialization.jsonObject(with: sent) as! [String: Any]), sidebar)
    }

    func testTheAppHearsWhatSyncKnewBeforeItsPlan() throws {
        let tab = SidebarSnapshot.Tab(id: UUID(), url: "https://example.com", title: "Example")
        let profile = SidebarSnapshot.Profile(id: UUID(), name: "Me", icon: "person", favorites: [tab])
        let known = SidebarSnapshot(profiles: [profile], spaces: [.init(id: UUID(), name: "Home", icon: "house.fill", colorHex: "#111827", profile: profile.id, pinned: [], tabs: [])])
        var plan = known
        plan.profiles[0].favorites = []
        let (was, write) = (SidebarState.snapshot, CoreEvents.write)
        defer { SidebarState.snapshot = was; CoreEvents.write = write }
        nonisolated(unsafe) var heard: [Data] = []
        SidebarState.snapshot = known
        CoreEvents.write = { heard.append($0) }
        SyncSidebar().apply(plan, includeTabs: true, icons: [:])
        let sent = try heard.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }.first { $0["event"] as? String == "sidebar.apply" }
        let data = try XCTUnwrap(sent?["data"] as? [String: Any])
        XCTAssertEqual(SidebarJSON.snapshot(data), plan)
        XCTAssertEqual(SidebarJSON.snapshot(data["before"] as! [String: Any]), known)
    }

    func testAnExportedFileIsImported() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bookmarks-\(UUID().uuidString).html")
        defer { try? FileManager.default.removeItem(at: file) }
        try """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p><DT><A HREF="https://imported.example/">Imported</A></DL><p>
        """.write(to: file, atomically: true, encoding: .utf8)
        let read = try await ask("import.file", ["path": file.path, "profile": profile]) as! [String: Any]
        XCTAssertEqual((read["counts"] as? [String: Int])?["bookmarks"], 1)
        let again = try await ask("import.file", ["path": file.path, "profile": profile]) as! [String: Any]
        XCTAssertEqual((again["counts"] as? [String: Int])?["bookmarks"], 0)
        let summary = try await ask("import.summary", ["bookmarks": 1, "cookies": 2]) as! [String: Any]
        XCTAssertEqual(summary["text"] as? String, "Imported 1 bookmark and 2 cookies.")
        let sources = try await ask("import.sources")
        XCTAssertNotNil(sources as? [[String: Any]])
    }

    func testCardsOnlyGoToSecurePagesAndListsHideTheirNumber() async throws {
        _ = try await ask("cards.save", ["profile": profile, "number": "4111 1111 1111 1111", "expiry": "01/88", "name": "Ada Lovelace"])
        defer { AutofillStore.shared.removeAll(for: UUID(uuidString: profile)!) }
        let shop = ["profile": profile, "field": "cc-number", "page": "https://shop.example", "origin": "https://pay.example.net"]
        let found = try await ask("cards.matches", shop) as! [String: Any]
        XCTAssertEqual(found["isOtherSite"] as? Bool, true)
        let card = (found["cards"] as! [[String: Any]])[0]
        XCTAssertFalse("\(card)".contains("411111"))
        for insecure in [["origin": "http://pay.example.net"], ["page": "http://shop.example"]] {
            let none = try await ask("cards.matches", shop.merging(insecure) { $1 })
            XCTAssertTrue(none is NSNull)
        }
        let filled = try await ask("cards.fill", ["id": card["id"]!, "origin": "https://pay.example.net"]) as! [String: Any]
        XCTAssertEqual((filled["whole"] as? [String: Any])?["cc-number"] as? String, "4111111111111111")
        XCTAssertNil((filled["name"] as? [String: Any])?["cc-number"])
    }

    func testTheReadersPageIsMadeFromAnArticle() async throws {
        let script = try await ask("reader.script") as? String
        XCTAssertEqual(script?.contains("UNLIKELY"), true)
        let page = try await ask("reader.page", ["article": ["title": "A <b>", "html": "<p>Hello</p>", "minutes": 3], "theme": "sepia", "font": "sans", "size": 0]) as! String
        XCTAssertTrue(page.contains("A &lt;b&gt;") && page.contains("<p>Hello</p>") && page.contains("3 min read"))
        XCTAssertTrue(page.contains("data-theme=\"sepia\" data-font=\"sans\" style=\"--size:13px\""))
        let empty = await CoreServer.answer("reader.page", Params(values: ["article": ["title": "None"]]))
        XCTAssertNotNil(empty["error"])
    }
}
