import XCTest
@testable import Tuff

@MainActor
final class BrowserTests: XCTestCase {
    func testCommands() throws {
        let browser = Browser()
        XCTAssertFalse(AppCommand.closeTab.isEnabled(in: browser))
        let first = browser.newTab(url: URL(string: "https://a.example")), second = browser.newTab(url: URL(string: "https://b.example"))
        browser.save(second, in: .pinned)
        XCTAssertEqual(browser.orderedTabs.map(\.id), [second.id, first.id])
        AppCommand.nextTab.run(in: browser)
        XCTAssertEqual(browser.selectedID, first.id)
        AppCommand.nextTab.run(in: browser)
        XCTAssertEqual(browser.selectedID, second.id)
        XCTAssertEqual(AppCommand.pin.title(in: browser), "Unpin Tab")
        AppCommand.pin.run(in: browser)
        XCTAssertNil(second.savedID)
        AppCommand.duplicate.run(in: browser)
        XCTAssertEqual(browser.tabs.count, 3)
        XCTAssertEqual(browser.selectedTab?.url, second.url)
        AppCommand.closeTab.run(in: browser)
        XCTAssertTrue(AppCommand.reopenTab.isEnabled(in: browser))
        // No two of them on the same keys.
        let keys = AppCommand.allCases.compactMap(\.item).filter { !$0.input.isEmpty }.map { "\($0.modifiers.rawValue) \($0.input)" }
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testDroppingTabs() {
        let browser = Browser()
        let tabs = (1...3).map { browser.newTab(url: URL(string: "https://\($0).example")) }
        func dragged(_ id: UUID) -> DraggedTab { DraggedTab(id: id) }
        XCTAssertTrue(browser.dropAmongTabs(dragged(tabs[2].id), before: tabs[0].id))
        XCTAssertEqual(browser.openTabs.map(\.id), [tabs[2].id, tabs[0].id, tabs[1].id])
        XCTAssertTrue(browser.drop(dragged(tabs[0].id), in: .pinned, before: nil))
        XCTAssertTrue(browser.drop(dragged(tabs[1].id), in: .pinned, before: browser.pinned[0].id))
        XCTAssertEqual(browser.pinned.map(\.url), [tabs[1].url, tabs[0].url])
        XCTAssertTrue(browser.drop(dragged(browser.pinned[0].id), in: .favourites, before: nil))
        XCTAssertEqual(browser.favourites.map(\.url), [tabs[1].url])
        let folder = browser.makeFolder(named: "Folder", around: browser.pinned[0].id)!
        XCTAssertFalse(browser.drop(dragged(folder), in: .favourites, before: nil))
        XCTAssertTrue(browser.drop(dragged(tabs[2].id), intoFolder: folder))
        XCTAssertEqual(browser.pinnedItems.count, 1)
        XCTAssertEqual(browser.pinned.count, 2)
        // Back among the ordinary tabs, still open.
        XCTAssertTrue(browser.dropAmongTabs(dragged(browser.favourites[0].id), before: nil))
        XCTAssertEqual(browser.openTabs.map(\.id), [tabs[1].id])
        XCTAssertTrue(browser.favourites.isEmpty)
        // A link from another app.
        XCTAssertTrue(browser.dropAmongTabs(DraggedTab(url: URL(string: "https://new.example")), before: tabs[1].id))
        XCTAssertEqual(browser.openTabs.first?.url?.host(), "new.example")
        XCTAssertFalse(browser.dropAmongTabs(DraggedTab(url: URL(string: "file:///etc/hosts")), before: nil))
    }

    func testSplitView() throws {
        let browser = Browser()
        browser.setWide(true)
        let tabs = (1...3).map { browser.newTab(url: URL(string: "https://\($0).example")) }
        browser.select(tabs[0])
        browser.openInSplit(tabs[1])
        XCTAssertEqual(browser.shownSplit?.leading.id, tabs[0].id)
        XCTAssertEqual(browser.selectedID, tabs[1].id)
        XCTAssertTrue(browser.isShowing(tabs[0]))
        // Another on the leading side takes the first's place.
        XCTAssertTrue(browser.dropBesidePage(DraggedTab(id: tabs[2].id), leading: true))
        XCTAssertEqual(browser.shownSplit?.split, TabSplit(leading: tabs[2].id, trailing: tabs[1].id))
        XCTAssertFalse(browser.isShowing(tabs[0]))
        browser.resizeSplit(to: 0.9)
        XCTAssertEqual(browser.shownSplit?.split.fraction, 0.75)
        browser.swapSplit()
        XCTAssertEqual(browser.shownSplit?.split, TabSplit(leading: tabs[1].id, trailing: tabs[2].id, fraction: 0.25))
        // It's there again after a relaunch.
        let data = try JSONEncoder().encode(browser.sessionFile), next = Browser()
        next.restore(from: try JSONDecoder().decode(SessionFile.self, from: data))
        next.setWide(true)
        XCTAssertEqual(next.shownSplit?.split, browser.shownSplit?.split)
        // Narrow, only the one page shows.
        next.setWide(false)
        XCTAssertNil(next.shownSplit)
        // Closing one leaves the other.
        browser.select(tabs[1])
        browser.close(tabs[1])
        XCTAssertEqual(browser.selectedID, tabs[2].id)
        XCTAssertNil(browser.shownSplit)
        XCTAssertEqual(browser.sessionFile.splits, [])
        browser.select(tabs[0])
        browser.askForSplit()
        browser.open(URL(string: "https://new.example")!)
        XCTAssertEqual(browser.shownSplit?.leading.id, tabs[0].id)
        XCTAssertFalse(browser.searchShown)
    }

    func testReopeningAClosedTab() {
        let browser = Browser()
        let first = browser.newTab(url: URL(string: "about:blank#1")), second = browser.newTab(url: URL(string: "about:blank#2"))
        browser.save(first, in: .pinned)
        let pin = first.savedID
        browser.close(first)
        browser.close(second)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.selectedTab?.url, second.url)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.selectedTab?.url, first.url)
        XCTAssertEqual(browser.selectedTab?.savedID, pin)
        XCTAssertTrue(browser.closedTabs.isEmpty)
        browser.setIncognito(true)
        browser.close(browser.newTab(url: URL(string: "about:blank#3")))
        XCTAssertTrue(browser.closedTabs.isEmpty)
    }

    private func makeBrowser() -> Browser {
        let defaults = UserDefaults(suiteName: "tuff.tests.\(UUID().uuidString)")!
        return Browser(settings: AppSettings(defaults: defaults))
    }

    private func temporaryFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    func testTypedTextGoesToAnAddressOrASearch() {
        let browser = makeBrowser()
        XCTAssertEqual(browser.destination(for: "example.com", mode: .engine)?.absoluteString, "https://example.com")
        XCTAssertEqual(browser.destination(for: "key glock", mode: .engine)?.host(), "www.google.com")
        XCTAssertNil(browser.destination(for: "   ", mode: .engine))
    }

    func testAIModeIsGoogleWithTheAIModeParameter() throws {
        let url = try XCTUnwrap(makeBrowser().destination(for: "key glock net worth", mode: .aiMode))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host(), "www.google.com")
        XCTAssertEqual(items.first { $0.name == "udm" }?.value, "50")
        XCTAssertEqual(items.first { $0.name == "q" }?.value, "key glock net worth")
    }

    func testAgentFindIsNotAvailableYet() {
        XCTAssertFalse(SearchMode.agentFind.isAvailable)
        XCTAssertNil(makeBrowser().destination(for: "anything", mode: .agentFind))
    }

    func testBangsGoStraightToTheirSiteUnlessTurnedOff() {
        let browser = makeBrowser()
        XCTAssertEqual(browser.destination(for: "!yt cats", mode: .engine)?.host(), "www.youtube.com")
        browser.settings.bangs = false
        XCTAssertEqual(browser.destination(for: "!yt cats", mode: .engine)?.host(), "www.google.com")
    }

    func testABangAndASpaceBecomeAChip() {
        let browser = makeBrowser(), model = SearchModel()
        model.start(browser: browser)
        model.edited("!yt", browser: browser)
        XCTAssertNil(model.chip)
        model.edited("!yt ", browser: browser)
        XCTAssertEqual(model.chip?.trigger, "yt")
        XCTAssertEqual(model.text, "")
        model.typedChanged(browser: browser)
        XCTAssertEqual(model.suggestions.items.map(\.text), ["YouTube"])
        model.edited("cats", browser: browser)
        model.typedChanged(browser: browser)
        XCTAssertEqual(model.suggestions.items.first?.detail, "Search YouTube")
        model.submit(browser: browser)
        XCTAssertEqual(browser.tabs.last?.url?.absoluteString, "https://www.youtube.com/results?search_query=cats")
    }

    func testDeletingAChipGivesTheBangBack() {
        let browser = makeBrowser(), model = SearchModel()
        XCTAssertFalse(model.removeChip())
        model.edited("!yt ", browser: browser)
        XCTAssertTrue(model.removeChip())
        XCTAssertNil(model.chip)
        XCTAssertEqual(model.text, "!yt")
        model.edited("!yt cats", browser: browser)
        XCTAssertTrue(model.removeChip())
        XCTAssertEqual(model.text, "cats")
    }

    func testASuggestedSearchGoesToTheBangTypedAfterIt() {
        let browser = makeBrowser(), model = SearchModel()
        model.edited("cats !yt", browser: browser)
        XCTAssertEqual(model.bang(browser: browser)?.position, .trailing)
        model.pick(Suggestion(kind: .search, text: "cats musical", detail: nil), browser: browser)
        XCTAssertEqual(browser.tabs.last?.url?.host(), "www.youtube.com")
    }

    func testBangsTurnedOffStayText() {
        let browser = makeBrowser(), model = SearchModel()
        browser.settings.bangs = false
        model.edited("!yt cats", browser: browser)
        XCTAssertNil(model.chip)
        XCTAssertNil(model.bang(browser: browser))
        XCTAssertEqual(model.text, "!yt cats")
    }

    func testTheEngineSettingPicksTheSearch() {
        let browser = makeBrowser()
        browser.settings.searchEngine = .duckduckgo
        XCTAssertEqual(browser.destination(for: "cats", mode: .engine)?.host(), "duckduckgo.com")
    }

    func testSettingsComeBackFromTheDefaults() {
        let defaults = UserDefaults(suiteName: "tuff.tests.\(UUID().uuidString)")!
        let first = AppSettings(defaults: defaults)
        first.searchEngine = .kagi
        first.saveHistory = false
        let second = AppSettings(defaults: defaults)
        XCTAssertEqual(second.searchEngine, .kagi)
        XCTAssertFalse(second.saveHistory)
        XCTAssertEqual(second.profileID, first.profileID, "the profile keeps its identity")
    }

    func testClosingTheShowingTabShowsTheMostRecentlyUsedOne() {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example")!)
        let b = browser.newTab(url: URL(string: "https://b.example")!)
        let c = browser.newTab(url: URL(string: "https://c.example")!)
        browser.select(a)
        browser.select(c)
        browser.close(c)
        XCTAssertEqual(browser.selectedID, a.id)
        XCTAssertEqual(browser.tabs.map(\.id), [a.id, b.id])
    }

    func testSwipingStopsAtTheEnds() {
        let browser = makeBrowser()
        let a = browser.newTab(url: URL(string: "https://a.example")!)
        let b = browser.newTab(url: URL(string: "https://b.example")!)
        browser.selectAdjacent(1)
        XCTAssertEqual(browser.selectedID, b.id)
        browser.selectAdjacent(-1)
        browser.selectAdjacent(-1)
        XCTAssertEqual(browser.selectedID, a.id)
    }

    func testTheSessionComesBackAsItWasLeft() throws {
        let browser = makeBrowser()
        browser.newTab(url: URL(string: "https://a.example/page")!)
        let b = browser.newTab(url: URL(string: "https://b.example")!)
        browser.select(b)
        let file = temporaryFile("session.json")
        browser.sessionFile.save(to: file)

        let restored = makeBrowser()
        restored.restore(from: SessionFile.load(from: file))
        XCTAssertEqual(restored.tabs.map(\.url), browser.tabs.map(\.url))
        XCTAssertEqual(restored.selectedID, b.id)
        XCTAssertFalse(restored.tabs.contains(where: \.isLoaded), "restored tabs wait until they're shown")
    }

    func testTheMenuAddressReplacesThePageButASearchOpensANewTab() {
        let browser = makeBrowser()
        let tab = browser.newTab(url: URL(string: "https://a.example")!)
        browser.openPageMenu()
        XCTAssertTrue(browser.showsPageMenu)
        browser.editAddress()
        XCTAssertTrue(browser.searchShown)
        XCTAssertEqual(browser.addressToEdit, "https://a.example")
        browser.submit("  ", mode: .engine)
        XCTAssertTrue(browser.searchShown)
        browser.submit("b.example", mode: .engine)
        XCTAssertEqual(browser.tabs.count, 1)
        XCTAssertEqual(tab.url?.host(), "b.example")
        XCTAssertNil(browser.panel)

        browser.openSearch()
        XCTAssertNil(browser.addressToEdit)
        browser.submit("c.example", mode: .engine)
        XCTAssertEqual(browser.tabs.count, 2)
        XCTAssertFalse(browser.panelOnScreen)
    }

    func testThePlusStartsWithTheSearchThatsShowing() {
        let browser = makeBrowser()
        browser.newTab(url: URL(string: "https://www.google.ca/search?q=key+glock&udm=2")!)
        browser.openSearchFromBar()
        XCTAssertEqual(browser.addressToEdit, "key glock")
        browser.submit("cats", mode: .engine)
        XCTAssertEqual(browser.tabs.count, 2)
        browser.openSearch()
        XCTAssertNil(browser.addressToEdit)
        browser.closePanel()
        for other in ["https://github.com/search?q=swift", "https://www.google.com/", "https://a.example"] {
            browser.newTab(url: URL(string: other)!)
            browser.openSearchFromBar()
            XCTAssertNil(browser.addressToEdit, other)
            browser.closePanel()
        }
    }

    /// Changing part of the search stays in its tab; typing over all of it, or clearing it, is for a new one.
    func testAnEditedSearchStaysInItsTab() throws {
        let results = URL(string: "https://www.google.com/search?q=key+glock")!
        func run(_ change: (SearchModel) -> Void) -> Browser {
            let browser = makeBrowser(), model = SearchModel()
            browser.newTab(url: results)
            browser.openSearchFromBar()
            model.start(browser: browser)
            change(model)
            model.submit(browser: browser)
            return browser
        }
        let edited = run { $0.text = "key glock songs" }
        XCTAssertEqual(edited.tabs.map { $0.url.flatMap(SuggestionList.searchQuery) }, ["key glock songs"])
        XCTAssertEqual(run { _ in }.tabs.count, 1, "the same search again")
        XCTAssertEqual(run { $0.text = ""; $0.text = "cats" }.tabs.count, 2)
        XCTAssertEqual(run { $0.startedOver = true; $0.text = "cats" }.tabs.count, 2)
    }

    /// The address the field starts with counts as nothing typed until it's changed.
    func testAnUntouchedAddressIsNothingTyped() {
        let browser = makeBrowser()
        browser.newTab(url: URL(string: "https://a.example")!)
        browser.editAddress()
        let model = SearchModel()
        model.start(browser: browser)
        XCTAssertEqual(model.text, "https://a.example")
        XCTAssertEqual(model.typed, "")
        model.text = ""
        XCTAssertEqual(model.typed, "")
        model.text = "doom"
        XCTAssertEqual(model.typed, "doom")
    }
}

final class SiteOptionsTests: XCTestCase {
    func testZoomStepsAndDesktopAreKeptPerSite() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-site-options.json")
        let options = SiteOptions(file: file)
        let page = URL(string: "https://www.example.com/a")!
        XCTAssertEqual(options.zoom(for: page), 1)
        XCTAssertEqual(options.stepZoom(for: page, in: true), 1.15)
        XCTAssertEqual(options.stepZoom(for: page, in: true), 1.25)
        options.setDesktop(!SiteOptions.desktopByDefault, for: page)
        options.save()

        let again = SiteOptions(file: file)
        XCTAssertEqual(again.zoom(for: URL(string: "https://example.com/b")!), 1.25, "www. is the same site")
        XCTAssertNotEqual(again.wantsDesktop(page), SiteOptions.desktopByDefault)
        XCTAssertEqual(again.wantsDesktop(URL(string: "https://other.example")!), SiteOptions.desktopByDefault)
    }

    func testTypedZoom() {
        XCTAssertEqual(SiteOptions.typedZoom("130"), 1.3)
        XCTAssertEqual(SiteOptions.typedZoom(" 90% "), 0.9)
        XCTAssertEqual(SiteOptions.typedZoom("5"), 0.5)
        XCTAssertEqual(SiteOptions.typedZoom("9000"), 3)
        for text in ["", "%", "big", "0", "-20"] { XCTAssertNil(SiteOptions.typedZoom(text), text) }

        let options = SiteOptions(file: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-site-options.json"))
        let page = URL(string: "https://example.com")!
        options.setZoom(1.3, for: page)
        XCTAssertEqual(options.stepZoom(for: page, in: true), 1.5, "The next step from what was typed")
        options.resetZoom(for: page)
        XCTAssertTrue(options.entries.isEmpty)
    }

    func testBackToNormalLeavesNothingStored() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-site-options.json")
        let options = SiteOptions(file: file)
        let page = URL(string: "https://example.com")!
        _ = options.stepZoom(for: page, in: false)
        _ = options.stepZoom(for: page, in: true)
        XCTAssertTrue(options.entries.isEmpty)
    }
}

final class SuggestionParsingTests: XCTestCase {
    func testRecentSearchesComeFromSearchEnginesResults() {
        func visit(_ address: String) -> HistoryEntry {
            HistoryEntry(url: URL(string: address)!, title: "", lastVisit: Date(), visits: 1)
        }
        let visits = [
            visit("https://www.google.com/search?q=mr+key+glock&sca_esv=1"),
            visit("https://example.com/search?q="),
            visit("https://duckduckgo.com/?q=cats&ia=web"),
            visit("https://example.com/page?q=not+a+search"),
            visit("https://www.bing.com/search?q=Mr%20Key%20Glock"),
            visit("https://search.brave.com/search?q=dogs"),
        ]
        XCTAssertEqual(SuggestionList.recentSearches(in: visits, limit: 3), ["mr key glock", "cats", "dogs"])
    }

    func testOpenSearchAnswers() {
        let data = Data(#"["key glock",["key glock pooh shiesty","key glock young dolph"]]"#.utf8)
        XCTAssertEqual(SuggestionList.parse(data), ["key glock pooh shiesty", "key glock young dolph"])
    }

    func testLatin1Answers() {
        let data = "[\"caf\",[\"café\"]]".data(using: .isoLatin1)!
        XCTAssertEqual(SuggestionList.parse(data), ["café"])
    }

    func testPhraseListAnswers() {
        let data = Data(#"[{"phrase":"cats"},{"phrase":"cats musical"}]"#.utf8)
        XCTAssertEqual(SuggestionList.parse(data), ["cats", "cats musical"])
    }
}

final class SuggestionOrderTests: XCTestCase {
    @MainActor
    func testWhatWasTypedComesFirstAndOnlyOnce() {
        let items = SuggestionList.merge(typed: "Doom", local: (top: [], rest: []), engine: ["doom", "doom eternal"])
        XCTAssertEqual(items.map(\.text), ["Doom", "doom eternal"])
        XCTAssertEqual(items.map(\.kind), [.typed, .search])
    }
}
