import Network
import WebKit
import XCTest
@testable import Tuff

/// A page that asks before it is left (`beforeunload`), and links on it to files and to pages.
@MainActor
final class LeaveCheckTests: XCTestCase {
    private let tabID = 78
    private let owner = "leave-test"
    private var server: LeaveServer!
    private var browser: BrowserState!
    private var tab: Tab!
    private var dialogs = 0
    /// What the "Leave this page?" card is answered with.
    private var leaves = false
    private var files: [String] = []
    private let handOver = LeaveCheck.handOver

    override func setUp() async throws {
        server = try LeaveServer()
        browser = BrowserState.makeIncognito()
        tab = browser.newTab(url: nil, select: false)
        dialogs = 0
        files = []
        LeaveCheck.handOver = { [weak self] _, _, name, _, completion in
            self?.files.append(name)
            completion(nil)
        }
        // Answered as an extension debugging the page would, so no card goes on screen.
        ExtensionDebugger.shared.testEventSink = { [weak self] _, method, _ in
            guard let self, method == "Page.javascriptDialogOpening" else { return }
            self.dialogs += 1
            DispatchQueue.main.async {
                try? ExtensionDebugger.shared.sendCommandForTesting(
                    tabID: self.tabID, extensionID: self.owner, method: "Page.handleJavaScriptDialog",
                    params: ["accept": self.leaves], finish: { _ in }, fail: { XCTFail("\($0)") })
            }
        }
        let webView = tab.wake()
        try ExtensionDebugger.shared.attachForTesting(tab: tab, tabID: tabID, extensionID: owner)
        try ExtensionDebugger.shared.sendCommandForTesting(
            tabID: tabID, extensionID: owner, method: "Page.enable", params: [:], finish: { _ in }, fail: { XCTFail("\($0)") })
        webView.load(URLRequest(url: server.url("/dirty")))
        try await wait("the page") { webView.title == "dirty" && !webView.isLoading }
        // Something the page is still fetching, which going anywhere would stop.
        _ = try await webView.evaluateJavaScript("""
        window.transfer = 'running'; fetch('/slow').then(r => r.text()).then(t => { transfer = t }, () => { transfer = 'stopped' }); 0
        """)
        try await wait("the transfer") { self.server.requests.contains("/slow") }
    }

    override func tearDown() async throws {
        try? ExtensionDebugger.shared.detachForTesting(tabID: tabID, extensionID: owner)
        ExtensionDebugger.shared.testEventSink = nil
        LeaveCheck.handOver = handOver
        tab.tearDown()
        server.stop()
    }

    private func wait(_ what: String, until done: () async throws -> Bool) async throws {
        for _ in 0..<250 {
            if try await done() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Waited too long for \(what)")
    }

    private func follow(_ path: String) async throws {
        _ = try await tab.webView?.evaluateJavaScript("document.getElementById('link').href = '\(path)'; document.getElementById('link').click(); 0")
    }

    private func transfer() async throws -> String? {
        try await tab.webView?.evaluateJavaScript("window.transfer") as? String
    }

    func testAFileDownloadsWithoutAskingOrDisturbingThePage() async throws {
        for path in ["/file", "/unshowable"] {
            files = []
            try await follow(path)
            try await wait("the download of \(path)") { !self.files.isEmpty }
            XCTAssertNil(tab.leaveCheck)
            XCTAssertNil(tab.pendingURL)
            XCTAssertEqual(server.requests.filter { $0 == path }.count, 1, "Links can work only once")
        }
        XCTAssertEqual(dialogs, 0)
        XCTAssertEqual(tab.webView?.title, "dirty")
        server.finishSlow()
        try await wait("the transfer to end") { try await self.transfer() != "running" }
        let ended = try await transfer()
        XCTAssertEqual(ended, "whole")
    }

    func testTheFileIsSaved() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = AppSettings.shared.downloads
        AppSettings.shared.downloads.folderPath = folder.path
        AppSettings.shared.downloads.askWhereToSave = false
        AppSettings.shared.downloads.openSafeFiles = false
        AppSettings.shared.downloads.showPanelOnStart = false
        LeaveCheck.handOver = handOver
        let manager = DownloadManager.shared
        let before = manager.items.map(ObjectIdentifier.init)
        defer {
            manager.items.filter { !before.contains(ObjectIdentifier($0)) }.forEach { manager.remove($0, deleteFile: false) }
            AppSettings.shared.downloads = settings
            try? FileManager.default.removeItem(at: folder)
        }
        try await follow("/file")
        try await wait("the file") { manager.items.first { !before.contains(ObjectIdentifier($0)) }?.state == .finished }
        let saved = folder.appendingPathComponent("a.txt")
        XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "file")
        XCTAssertEqual(dialogs, 0)
        XCTAssertEqual(server.requests.filter { $0 == "/file" }.count, 1)
    }

    func testStayingKeepsThePage() async throws {
        try await follow("/page")
        try await wait("the card") { self.dialogs == 1 && self.tab.leaveCheck == nil }
        XCTAssertEqual(files, [])
        XCTAssertEqual(tab.webView?.title, "dirty")
        XCTAssertFalse(tab.beforeUnloadShowing)
        server.finishSlow()
        try await wait("the transfer to end") { try await self.transfer() != "running" }
        let ended = try await transfer()
        XCTAssertEqual(ended, "whole")
    }

    func testLeavingAsksOnceAndLoadsThePage() async throws {
        leaves = true
        try await follow("/page")
        try await wait("the next page") { self.tab.webView?.title == "next" }
        XCTAssertEqual(dialogs, 1)
        XCTAssertNil(tab.leaveAgreed)
        XCTAssertEqual(files, [])
    }

    func testStoppingCallsTheLinkOff() async throws {
        try await follow("/never")
        try await wait("the request") { self.server.requests.contains("/never") }
        XCTAssertTrue(tab.isLoading)
        tab.stop()
        XCTAssertNil(tab.leaveCheck)
        XCTAssertFalse(tab.isLoading)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(dialogs, 0)
        XCTAssertEqual(tab.webView?.title, "dirty")
    }

    func testClosingTheTabStillAsks() async throws {
        var closed = false
        tab.requestClose { closed = true }
        try await wait("the card") { self.dialogs == 1 && !self.tab.beforeUnloadShowing }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(closed)
        XCTAssertNil(tab.pendingClose)
    }

    func testFolderWaitsForTheLastPageToAgreeToClose() async throws {
        let folder = Folder(name: "Work")
        folder.tabs = [tab]
        browser.currentSpace.tabItems = [.folder(folder)]
        browser.closeTabs(in: folder)
        try await wait("Stay") { self.dialogs == 1 && self.tab.pendingClose == nil }
        XCTAssertTrue(browser.currentSpace.isTabFolder(folder))
        leaves = true
        browser.closeTabs(in: folder)
        try await wait("Leave") { !self.browser.currentSpace.isTabFolder(folder) }
        XCTAssertTrue(browser.currentSpace.tabItems.isEmpty)
    }

    func testWhatCountsAsAFile() throws {
        func isFile(_ type: String, _ headers: [String: String] = [:], path: String = "/x") throws -> Bool {
            let url = try XCTUnwrap(URL(string: "https://example.com\(path)"))
            let fields = headers.merging(["Content-Type": type]) { a, _ in a }
            return LeaveCheck.isFile(try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)))
        }
        XCTAssertTrue(try isFile("text/html", ["Content-Disposition": "Attachment; filename=a.html"]))
        XCTAssertTrue(try isFile("application/zip", path: "/a.zip"))
        XCTAssertTrue(try isFile("application/octet-stream", path: "/a.dmg"))
        for type in ["text/html", "image/png", "video/mp4", "audio/mpeg", "application/pdf", "application/json", "application/xhtml+xml",
                     "application/ld+json", "application/vnd.apple.mpegurl"] {
            XCTAssertFalse(try isFile(type), type)
        }
        XCTAssertFalse(try isFile("application/pdf", ["Content-Disposition": "inline"]))
    }
}

/// A small loopback server: a page that asks before it is left, files, and an answer that waits.
private final class LeaveServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "tuff.test.leave-server")
    private let port: UInt16
    private var seen: [String] = []
    private var slow: [NWConnection] = []
    private var held: [NWConnection] = []

    var requests: [String] { queue.sync { seen } }
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        var answer: ((NWConnection, String) -> Void)?
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ")
                if line.count > 1 { answer?(connection, String(line[1])) } else { connection.cancel() }
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port?.rawValue else {
            throw NSError(domain: "LeaveServer", code: 1)
        }
        self.port = port
        queue.sync { answer = { [weak self] in self?.answer($0, $1) } }
    }

    func stop() {
        listener.cancel()
        queue.sync { (slow + held).forEach { $0.cancel() } }
    }

    /// Lets the page's own transfer end.
    func finishSlow() {
        queue.sync {
            slow.forEach { connection in connection.send(content: Data("ole".utf8), completion: .contentProcessed { _ in connection.cancel() }) }
            slow = []
        }
    }

    private func answer(_ connection: NWConnection, _ path: String) {
        seen.append(path)
        func send(_ type: String, _ body: String, extra: String = "") {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\n\(extra)Connection: close\r\n\r\n"
            connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
        switch path {
        case "/dirty":
            send("text/html", """
            <title>dirty</title><a id=link>x</a>
            <script>addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = 'x' })</script>
            """)
        case "/page": send("text/html", "<title>next</title>")
        case "/file": send("text/plain", "file", extra: "Content-Disposition: attachment; filename=a.txt\r\n")
        case "/unshowable": send("application/zip", "file")
        case "/slow":
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nwh"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            slow.append(connection)
        case "/never": held.append(connection)
        default: send("text/plain", "")
        }
    }
}
