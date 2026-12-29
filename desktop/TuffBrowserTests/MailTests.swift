import WebKit
import XCTest
@testable import Tuff

final class MailTests: XCTestCase {
    private func message(_ text: String) -> MailMessage {
        MailMessage(Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8))
    }

    /// Text and HTML, a picture the HTML shows, and three files.
    private static let full = """
    From: "Northwind, Inc." <news@northwind.example>
    To: ann@example.com, Team: bob@example.com, "C \\"D\\" E" <c@example.com>;
    Subject: =?UTF-8?Q?Caf=C3?=
     =?UTF-8?Q?=A9_news?=
    Date: Tue, 29 Dec 2026 09:15:00 -0500 (EST)
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="outer"

    Not shown.
    --outer
    Content-Type: multipart/alternative; boundary=inner

    --inner
    Content-Type: text/plain

    Plain
    --inner
    Content-Type: multipart/related; boundary="rel"

    --rel
    Content-Type: text/html; charset=iso-8859-1
    Content-Transfer-Encoding: quoted-printable

    <p>Caf=E9 =
    time</p><img src=3D"cid:logo@x"><script>document.title =3D 'ran'; parent.document.title =3D 'ran'</script><a id=3D"a" href=3D"https://example.com/">A</a>
    --rel
    Content-Type: image/png; name=logo.png
    Content-ID: <logo@x>
    Content-Transfer-Encoding: base64

    iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==
    --rel--
    --inner--
    --outer
    Content-Type: application/pdf
    Content-Disposition: attachment; filename*0*=utf-8''R%C3%A9sum; filename*1="e.pdf"
    Content-Transfer-Encoding: base64

    JVBERi0x
    --outer
    Content-Type: text/plain; name="notes.txt"
    Content-Disposition: attachment

    one
    two
    --outer
    Content-Type: message/rfc822

    Subject: Before/after

    Inner
    --outer--
    After.
    """

    // MARK: - Reading

    func testHeaders() {
        let mail = message(Self.full)
        XCTAssertEqual(mail.subject, "Café news")
        XCTAssertEqual(mail.addresses("from"), [.init(name: "Northwind, Inc.", address: "news@northwind.example")])
        XCTAssertEqual(mail.addresses("To"), [
            .init(name: "", address: "ann@example.com"), .init(name: "", address: "bob@example.com"), .init(name: "C \"D\" E", address: "c@example.com"),
        ])
        XCTAssertEqual(mail.date, ISO8601DateFormatter().date(from: "2026-12-29T14:15:00Z"))
        XCTAssertEqual(MailMessage.parseDate("3 Mar 26 08:05 GMT"), ISO8601DateFormatter().date(from: "2026-03-03T08:05:00Z"))
        XCTAssertNil(MailMessage.parseDate("yesterday"))
        XCTAssertNil(MailMessage.parseDate("99 Foo 2026 99:99"))
        XCTAssertEqual(MailMessage.decodeWords("a =?iso-2022-jp?B?GyRCJDMbKEI=?= b =?utf-8?q?broken"), "a こ b =?utf-8?q?broken")
        // A name can't be turned around to hide what kind of file it is.
        XCTAssertEqual(MailMessage.clean("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
    }

    func testPartsAndFiles() throws {
        let mail = message(Self.full)
        let content = mail.content()
        XCTAssertEqual(content.pieces.count, 1)
        guard case .html(let html) = try XCTUnwrap(content.pieces.first) else { return XCTFail("the HTML wasn't chosen") }
        XCTAssertTrue(mail.text(of: html).hasPrefix("<p>Café time</p>"))
        XCTAssertEqual(content.pictures.map(\.name), ["logo@x"])
        XCTAssertEqual(content.attachments.map(\.filename), ["Résume.pdf", "notes.txt", "Before_after.eml"])
        XCTAssertEqual(content.attachments.map { mail.bytes(of: $0.part) }.first, Data("%PDF-1".utf8))
        XCTAssertEqual(mail.bytes(of: content.attachments[1].part), Data("one\r\ntwo".utf8))
        for file in content.attachments { XCTAssertEqual(mail.size(of: file.part), mail.bytes(of: file.part).count) }
    }

    func testPlainTextQuotesAndFlow() {
        let html = MailRenderer.textHTML("Hello \nthere <b>\n\n> Older \n> text\nSee https://example.com/a", flowed: true)
        XCTAssertEqual(html, "<div>Hello there &lt;b&gt;\n\n</div><blockquote>Older text</blockquote><div>See "
            + "<a target=\"_blank\" rel=\"noopener noreferrer\" href=\"https://example.com/a\">https://example.com/a</a></div>")
        // However many ">" a line starts with, the page doesn't nest that deep.
        XCTAssertEqual(MailRenderer.textHTML(String(repeating: ">", count: 10_000) + "a").components(separatedBy: "<blockquote>").count, 9)
    }

    func testOddMessages() {
        XCTAssertEqual(message("").content().attachments.count, 0)
        // No headers at all, a mailbox file's first line, parts with no boundary.
        for (text, shown) in [("Just text", "Just text"), ("From a@b Tue\nSubject: x\n\nHi", "Hi"), ("Content-Type: multipart/mixed\n\nHi", "Hi")] {
            let mail = message(text)
            guard case .text(let part)? = mail.content().pieces.first else { XCTFail("nothing shown for \(text)"); continue }
            XCTAssertEqual(mail.text(of: part), shown)
        }
        let located = message("Content-Type: multipart/related; boundary=b\n\n--b\nContent-Type: text/html\n\n<td background='https://x.example/a.png'><p style=\"background:url(CID:two%40x)\">\n--b\nContent-Type: image/png\nContent-Location: https://x.example/a.png\n\nx\n--b\nContent-Type: image/gif\nContent-ID: <two@x>\n\nx\n--b\nContent-Type: image/gif\nContent-ID: <three@x>\n\nx\n--b--").content()
        XCTAssertEqual(located.pictures.map(\.name), ["https://x.example/a.png", "two@x"])
        XCTAssertEqual(located.attachments.map(\.filename), ["Picture.gif"])
        let locked = message("Content-Type: multipart/encrypted; boundary=b\n\n--b\nContent-Type: application/pgp-encrypted\n\nVersion: 1\n--b\nContent-Type: application/octet-stream; name=encrypted.asc\n\nabc\n--b--")
        XCTAssertTrue(locked.content().encrypted)
        XCTAssertEqual(locked.content().attachments.map(\.filename), ["encrypted.asc"])
        // Parts inside parts inside parts.
        let deep = (0..<500).map { "Content-Type: multipart/mixed; boundary=b\($0)\n\n--b\($0)\n" }.joined()
        _ = message(deep).content()
    }

    /// Every number and range comes from a file anyone can send: a bad one must never stop the app.
    func testDamagedFiles() {
        let good = Array(Self.full.utf8)
        // The same damage every time, so a failure can be found again.
        struct Seeded: RandomNumberGenerator {
            var state: UInt64 = 42
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state ^ (state >> 31)
            }
        }
        var random = Seeded()
        for _ in 0..<400 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...20, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            bytes = Array(bytes.prefix(Int.random(in: 0...bytes.count, using: &random)))
            let mail = MailMessage(Data(bytes))
            let content = mail.content()
            _ = MailRenderer.pageHTML(for: mail, content: content, url: URL(fileURLWithPath: "/tmp/a.eml"), accentHex: "#000000", token: nil)
            for file in content.attachments { _ = mail.bytes(of: file.part) }
        }
    }

    func testDetection() {
        func kind(_ url: String, _ type: String) -> RenderedFileKind? {
            RenderedFileKind.of(response: URLResponse(url: URL(string: url)!, mimeType: type, expectedContentLength: 1, textEncodingName: nil))
        }
        XCTAssertEqual(RenderedFileKind.of(localURL: URL(fileURLWithPath: "/tmp/Hello.EML")), .mail)
        XCTAssertEqual(kind("https://example.com/message/12", "message/rfc822"), .mail)
        XCTAssertEqual(kind("https://example.com/a.eml", "text/plain"), .mail)
        XCTAssertEqual(kind("https://example.com/a.eml", "application/octet-stream"), .mail)
        XCTAssertNil(kind("https://example.com/a.eml", "text/html"))
        XCTAssertEqual(kind("https://example.com/a.txt", "text/plain"), .text)
    }

    /// An attachment is read from the file as it is now, and only if it's still the same one.
    func testAttachmentsComeFromTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-mail-\(UUID().uuidString).eml")
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data(Self.full.utf8)
        try data.write(to: file)
        let mail = MailFile(url: file, data: data, content: MailMessage(data).content())
        XCTAssertEqual(mail.attachment(at: 0)?.data, Data("%PDF-1".utf8))
        XCTAssertNil(mail.attachment(at: 3))
        XCTAssertNil(mail.attachment(at: -1))
        try Data("Subject: other\n\nx".utf8).write(to: file)
        XCTAssertNil(mail.attachment(at: 0))
        let remote = MailFile(url: URL(string: "https://example.com/a.eml")!, data: data, content: MailMessage(data).content())
        XCTAssertEqual(remote.attachment(at: 1)?.filename, "notes.txt")
    }

    // MARK: - In a tab

    @MainActor
    func testTabShowsTheMessageWithoutRunningIt() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-mail-\(UUID().uuidString).eml")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(Self.full.utf8).write(to: file)
        let tab = BrowserState.makeIncognito().newTab(url: file, select: true)
        defer { tab.tearDown() }
        let webView = tab.wake()
        try await waitUntil { tab.renderedFileKind == .mail && tab.title == "Café news" && !webView.isLoading }
        XCTAssertNotNil(tab.mail)

        let frame = "document.querySelector('#paper iframe')"
        let sandbox = try await webView.evaluateJavaScript("\(frame).getAttribute('sandbox')") as? String
        XCTAssertEqual(sandbox, "allow-same-origin allow-popups allow-popups-to-escape-sandbox")
        try await waitUntil {
            (try? await webView.evaluateJavaScript("\(frame).offsetHeight > 50 && \(frame).contentDocument.images[0].naturalWidth === 1")) as? Bool == true
        }
        // The sandbox has to hold by itself, whatever the page's clean-up misses.
        let ran = try await webView.evaluateJavaScript("""
        (() => {
          const inner = \(frame).contentDocument;
          const script = inner.createElement('script');
          script.textContent = "parent.document.title = 'ran'";
          inner.body.append(script);
          const link = inner.createElement('a');
          link.href = "javascript:parent.document.title='ran'";
          inner.body.append(link);
          link.click();
          return document.title + ':' + inner.scripts.length + ':' + inner.getElementById('a').target;
        })()
        """) as? String
        XCTAssertEqual(ran, "Café news:1:_blank")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(tab.title, "Café news")

        let before = webView.backForwardList.backList.count
        let token = tab.mail?.token
        tab.reload()
        try await waitUntil { tab.mail != nil && tab.mail?.token != token && !webView.isLoading }
        XCTAssertEqual(webView.backForwardList.backList.count, before)
    }

    @MainActor
    func testClickingAnAttachmentSavesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-mail-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = AppSettings.shared.downloads
        AppSettings.shared.downloads.folderPath = folder.path
        AppSettings.shared.downloads.showPanelOnStart = false
        defer {
            AppSettings.shared.downloads = settings
            DownloadManager.shared.items.removeAll { $0.destination?.path.hasPrefix(folder.path) == true }
            try? FileManager.default.removeItem(at: folder)
        }
        let file = folder.appendingPathComponent("mail.eml")
        try Data(Self.full.utf8).write(to: file)
        let tab = BrowserState.makeIncognito().newTab(url: file, select: true)
        defer { tab.tearDown() }
        let webView = tab.wake()
        try await waitUntil { tab.mail != nil && !webView.isLoading }

        // Without the page's token there's no answer.
        _ = try? await webView.evaluateJavaScript("window.webkit.messageHandlers.tuffMail.postMessage({ token: 'x', type: 'save', index: 1 }); 0")
        _ = try await webView.evaluateJavaScript("document.querySelector('.file').click()")
        let saved = folder.appendingPathComponent("Résume.pdf")
        try await waitUntil { FileManager.default.fileExists(atPath: saved.path) }
        XCTAssertEqual(try Data(contentsOf: saved), Data("%PDF-1".utf8))
        XCTAssertFalse(try saved.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty ?? true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("notes.txt").path))
    }

    @MainActor
    private func waitUntil(_ condition: @escaping () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTFail("Timed out waiting for the page")
    }
}
