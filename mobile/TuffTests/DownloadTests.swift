import XCTest
@testable import Tuff

@MainActor
final class DownloadTests: XCTestCase {
    /// What iOS fetched goes into its place in the partial file, and only there.
    func testBackgroundPieceIsWrittenAtItsOffset() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let part = folder.appendingPathComponent("part"), piece = folder.appendingPathComponent("piece")
        try Data("0123456789".utf8).write(to: part)
        try Data("abc".utf8).write(to: piece)
        XCTAssertEqual(try BackgroundDownloads.copy(piece, into: part, at: 4), 3)
        XCTAssertEqual(try String(contentsOf: part, encoding: .utf8), "0123abc789")
    }

    /// Back after Tuff was ended in the middle of it: it goes on, in the app's folders as they are now, and no cookie
    /// was written down.
    func testRunningDownloadComesBackInterrupted() throws {
        let item = Download(name: "film.mp4", url: URL(string: "https://example.com/film.mp4"), isPrivate: false, profileID: nil, store: nil)
        var state = HTTPTransfer.State(url: item.url!)
        state.headers = ["Cookie": "secret=1", "Referer": "https://example.com/"]
        state.partPath = "/old/container/part"
        state.segments = [HTTPTransfer.Segment(start: 0, pos: 10, end: 100)]
        item.transferState = state
        let data = try JSONEncoder().encode(item.record)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
        let back = Download(record: try JSONDecoder().decode(Download.Record.self, from: data), store: nil)
        XCTAssertEqual(back.state, .paused)
        XCTAssertTrue(back.interrupted)
        XCTAssertEqual(back.transferState?.partPath, back.partFile.path)
        XCTAssertEqual(back.transferState?.segments, state.segments)
    }
}
