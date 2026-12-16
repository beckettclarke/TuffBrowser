import XCTest
@testable import Tuff

/// Bookmarks HTML files (`BookmarksHTML`): writing, reading what other browsers write, and where an import goes.
final class BookmarksHTMLTests: XCTestCase {

    private func parse(_ html: String) throws -> BookmarksHTML.Parsed {
        try XCTUnwrap(BookmarksHTML.parse(Data(html.utf8)))
    }

    private func titles(_ items: [Bookmark]) -> [String] { items.map { $0.isSeparator ? "—" : $0.title } }

    func testRoundTrip() throws {
        let added = Date(timeIntervalSince1970: 1_700_000_000)
        let list = [
            Bookmark(title: "Apple", url: URL(string: "https://www.apple.com/")!, dateAdded: added),
            Bookmark(title: "", url: URL(string: "https://github.com/")!, dateAdded: added),
            Bookmark(title: "Work & <Stuff>", url: nil, children: [
                Bookmark(title: "Docs \"quoted\"", url: URL(string: "https://example.com/a?b=1&c=2#x")!, dateAdded: added),
                Bookmark(title: "", url: nil, separator: true),
                Bookmark(title: "Empty", url: nil, dateAdded: added, dateGroupModified: added),
                Bookmark(title: "Bookmarklet", url: URL(string: "javascript:alert(%22hi%22)")!, dateAdded: added),
            ], dateAdded: added, dateGroupModified: added),
        ]
        let html = BookmarksHTML.export(list)
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE NETSCAPE-Bookmark-file-1>"))
        XCTAssertTrue(html.contains("PERSONAL_TOOLBAR_FOLDER=\"true\">Bookmarks bar</H3>"))
        XCTAssertTrue(html.contains("ADD_DATE=\"1700000000\""))

        let parsed = try parse(html)
        XCTAssertEqual(parsed.pageCount, 4)
        let plan = BookmarksHTML.plan(parsed, into: [], folderName: "Imported")
        XCTAssertNil(plan.folder)
        XCTAssertEqual(plan.added, 4)
        func strip(_ items: [Bookmark]) -> [String] {
            items.map { b in
                b.isSeparator ? "—" : "\(b.title)|\(b.url?.absoluteString ?? "")|\(b.dateAdded?.timeIntervalSince1970 ?? -1)[\(strip(b.children).joined(separator: ","))]"
            }
        }
        XCTAssertEqual(strip(plan.list), strip(list))
    }

    func testChromeFile() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1600000000" LAST_MODIFIED="1600000100" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://news.ycombinator.com/" ADD_DATE="1600000001" ICON="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQ">Hacker News</A>
                <DT><H3 ADD_DATE="1600000002" LAST_MODIFIED="0">Dev</H3>
                <DL><p>
                    <DT><A HREF="https://developer.mozilla.org/" ADD_DATE="1600000003">MDN Web Docs</A>
                </DL><p>
                <DT><A HREF="javascript:(function(){var s=document.createElement('script');s.src='https://x.example/a.js';document.body.appendChild(s)})();" ADD_DATE="1600000004">Bookmarklet</A>
                <DT><A HREF="chrome://settings/" ADD_DATE="1600000005">Settings</A>
            </DL><p>
            <DT><A HREF="https://example.org/other" ADD_DATE="1600000006">Loose in Other bookmarks</A>
        </DL><p>
        """
        let parsed = try parse(html)
        XCTAssertEqual(parsed.pageCount, 4, "chrome:// is a browser's own page and is left out")
        let bar = try XCTUnwrap(parsed.items.first { $0.id == parsed.barID })
        XCTAssertEqual(titles(bar.children), ["Hacker News", "Dev", "Bookmarklet"])
        XCTAssertEqual(bar.children[0].dateAdded, Date(timeIntervalSince1970: 1_600_000_001))
        let script = try XCTUnwrap(bar.children[2].url)
        XCTAssertEqual(script.scheme, "javascript")
        XCTAssertTrue(script.absoluteString.contains("document.createElement"))

        // Into an empty profile: the bar's pages on the bar, the loose ones in a folder after.
        let plan = BookmarksHTML.plan(parsed, into: [], folderName: "Imported")
        XCTAssertEqual(titles(plan.list), ["Hacker News", "Dev", "Bookmarklet", "Other Bookmarks"])
        XCTAssertEqual(plan.list[3].children.first?.url?.absoluteString, "https://example.org/other")
    }

    func testFirefoxFile() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <meta http-equiv="Content-Security-Policy"
              content="default-src 'self'; script-src 'none'; img-src data: *; object-src 'none'"></meta>
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks Menu</H1>

        <DL><p>
            <DT><A HREF="https://www.mozilla.org/en-US/firefox/central/" ADD_DATE="1700000000" LAST_MODIFIED="1700000000" ICON_URI="fake-favicon-uri:https://www.mozilla.org/" ICON="data:image/png;base64,AAAA">Getting Started</A>
            <HR>
            <DT><A HREF="place:sort=8&maxResults=10" ADD_DATE="1700000001">Most Visited</A>
            <DT><H3 ADD_DATE="1700000002" LAST_MODIFIED="1700000003" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks Toolbar</H3>
            <DD>Add bookmarks to this folder to see them displayed on the Bookmarks Toolbar
            <DL><p>
                <DT><A HREF="https://en.wikipedia.org/wiki/Caf%C3%A9" ADD_DATE="1700000004" SHORTCUTURL="w" TAGS="ref,wiki">Café &amp; Bar &#8212; Wikipedia &#x2764; &#39;n&#39;</A>
                <DD>A description
                <HR>
                <DT><A HREF="https://example.com/" ADD_DATE="1700000005">Example</A>
            </DL><p>
            <DT><H3 ADD_DATE="1700000006" LAST_MODIFIED="1700000007" UNFILED_BOOKMARKS_FOLDER="true">Other Bookmarks</H3>
            <DL><p>
                <DT><A HREF="https://example.net/" ADD_DATE="1700000008">Net</A>
            </DL><p>
        </DL>
        """
        let parsed = try parse(html)
        XCTAssertEqual(parsed.heading, "Bookmarks Menu")
        XCTAssertEqual(parsed.pageCount, 4, "place: queries aren't pages")
        let bar = try XCTUnwrap(parsed.items.first { $0.id == parsed.barID })
        XCTAssertEqual(bar.title, "Bookmarks Toolbar")
        XCTAssertEqual(titles(bar.children), ["Café & Bar — Wikipedia ❤ 'n'", "—", "Example"])
        XCTAssertEqual(bar.dateGroupModified, Date(timeIntervalSince1970: 1_700_000_003))

        let plan = BookmarksHTML.plan(parsed, into: [], folderName: "Imported")
        XCTAssertEqual(titles(plan.list), ["Café & Bar — Wikipedia ❤ 'n'", "—", "Example", "Bookmarks Menu", "Other Bookmarks"])
        XCTAssertEqual(titles(plan.list[3].children), ["Getting Started", "—"])
    }

    /// Safari marks no bar, writes no outer list or dates, and leaves attributes without values.
    func testSafariFile() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        \t<HTML>
        \t<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        \t<Title>Bookmarks</Title>
        \t<H1>Bookmarks</H1>
        \t<DT><H3 FOLDED>Favourites</H3>
        \t<DL><p>
        \t\t<DT><A HREF="https://www.apple.com/uk/">Apple</A>
        \t\t<DT><H3 FOLDED>News</H3>
        \t\t<DL><p>
        \t\t\t<DT><A HREF="https://www.bbc.co.uk/news">BBC News</A>
        \t\t</DL><p>
        \t</DL><p>
        \t<DT><H3 FOLDED>Bookmarks Menu</H3>
        \t<DL><p>
        \t</DL><p>
        \t<DT><H3 id="com.apple.ReadingList" FOLDED>Reading List</H3>
        \t<DL><p>
        \t\t<DT><A HREF="https://example.com/read">Read later</A>
        \t</DL><p>
        </HTML>
        """
        let parsed = try parse(html)
        XCTAssertEqual(parsed.pageCount, 3)
        let bar = try XCTUnwrap(parsed.items.first { $0.id == parsed.barID })
        XCTAssertEqual(bar.title, "Favourites")
        XCTAssertNil(bar.children[0].dateAdded)
        let plan = BookmarksHTML.plan(parsed, into: [], folderName: "Imported")
        XCTAssertEqual(titles(plan.list), ["Apple", "News", "Bookmarks Menu", "Reading List"])
        XCTAssertEqual(titles(plan.list[1].children), ["BBC News"])
    }

    /// Edge, and an old hand-edited file: missing close tags, lower case, unquoted values,
    /// Windows Latin-1 text, a folder with no list.
    func testEdgeAndUntidyFiles() throws {
        let edge = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1650000000" LAST_MODIFIED="1650000001" PERSONAL_TOOLBAR_FOLDER="true">Favorites bar</H3>
            <DL><p>
                <DT><A HREF="https://www.bing.com/" ADD_DATE="1650000002">Bing</A>
            </DL><p>
        </DL><p>
        """
        let parsedEdge = try parse(edge)
        XCTAssertEqual(parsedEdge.items.first { $0.id == parsedEdge.barID }?.title, "Favorites bar")

        let untidy = "<dl><dt><h3>Empty folder<dt><a href=https://a.example/ add_date=1500000000>First\n   link<dt><h3>Folder</h3><dl><dt><a href='https://b.example/'>Caf\u{E9}</a><dt><A HREF=\"https://c.example/\">C"
        var bytes = [UInt8](untidy.utf8)
        // "é" as Windows Latin-1, as old files have it.
        if let at = bytes.firstIndex(of: 0xC3) { bytes.replaceSubrange(at...(at + 1), with: [0xE9]) }
        let parsed = try XCTUnwrap(BookmarksHTML.parse(Data(bytes)))
        XCTAssertEqual(titles(parsed.items), ["Empty folder", "First link", "Folder"])
        XCTAssertEqual(parsed.items[1].dateAdded, Date(timeIntervalSince1970: 1_500_000_000))
        XCTAssertEqual(titles(parsed.items[2].children), ["Café", "C"])

        XCTAssertNil(BookmarksHTML.parse(Data("<html><body>Hello</body></html>".utf8)))
    }

    /// Into a profile with bookmarks: one new folder, nothing the profile has, and a second
    /// import of the same file adds nothing.
    func testImportIntoExistingBookmarksDoesNotDuplicate() throws {
        let html = """
        <DL><p>
            <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://a.example/">A</A>
                <DT><A HREF="https://b.example">B</A>
                <DT><A HREF="https://a.example/">A again</A>
            </DL><p>
        </DL><p>
        """
        let parsed = try parse(html)
        let existing = [Bookmark(title: "Mine", url: URL(string: "https://B.example/")!)]
        let first = BookmarksHTML.plan(parsed, into: existing, folderName: "Imported Dec 16, 2026")
        XCTAssertEqual(first.folder, "Imported Dec 16, 2026")
        XCTAssertEqual(first.added, 1)
        XCTAssertEqual(first.skipped, 2)
        XCTAssertEqual(titles(first.list), ["Mine", "Imported Dec 16, 2026"])
        XCTAssertEqual(titles(first.list[1].children), ["Bookmarks bar"])
        XCTAssertEqual(titles(first.list[1].children[0].children), ["A"])

        let second = BookmarksHTML.plan(parsed, into: first.list, folderName: "Imported Dec 17, 2026")
        XCTAssertEqual(second.added, 0)
        XCTAssertEqual(second.list, first.list)
    }

    func testTwentyThousandBookmarks() throws {
        var list: [Bookmark] = []
        for f in 0..<200 {
            var folder = Bookmark(title: "Folder \(f)", url: nil, dateAdded: Date())
            for p in 0..<100 {
                folder.children.append(Bookmark(title: "Page \(f)-\(p)", url: URL(string: "https://site\(f).example/page/\(p)?q=\(p)")!, dateAdded: Date()))
            }
            list.append(folder)
        }
        let data = Data(BookmarksHTML.export(list).utf8)
        let start = Date()
        let parsed = try XCTUnwrap(BookmarksHTML.parse(data))
        let plan = BookmarksHTML.plan(parsed, into: [], folderName: "Imported")
        let again = BookmarksHTML.plan(parsed, into: plan.list, folderName: "Imported again")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(parsed.pageCount, 20_000)
        XCTAssertEqual(plan.added, 20_000)
        XCTAssertEqual(again.added, 0)
        XCTAssertLessThan(elapsed, 5, "parsing and planning 20,000 bookmarks took \(elapsed) s")
    }
}
