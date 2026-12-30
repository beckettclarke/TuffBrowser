import AVFoundation
import JavaScriptCore
import WebKit
import XCTest
@testable import Tuff

/// The samples in `VideoSamples` are two seconds of a test pattern, ten frames a second with a key
/// frame each second, and a tone too quiet to hear.
final class VideoTests: XCTestCase {
    private func sample(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: nil))
    }

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-video-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    // MARK: - Finding the frames

    func testMatroskaIndex() throws {
        let index = try MatroskaReader.read(sample("h264.mkv"))
        let video = try XCTUnwrap(index.video)
        XCTAssertEqual(video.codec, .h264)
        XCTAssertEqual(video.width, 64)
        XCTAssertEqual(video.height, 36)
        XCTAssertEqual(video.samples.count, 20)
        XCTAssertEqual(video.samples.filter(\.isKey).count, 2)
        XCTAssertEqual(index.playableAudio.map(\.codec), [.aac])
        XCTAssertEqual(index.duration, 2, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(index.frameRate), 10, accuracy: 0.01)
        XCTAssertFalse(index.needsWebM)
        XCTAssertEqual(index.subtitles.first?.cues, [
            .init(start: 0.2, end: 1, text: "Hello there"), .init(start: 1.2, end: 1.8, text: "Two\nlines"),
        ])
    }

    func testWebMAndFLVIndex() throws {
        let vp9 = try MatroskaReader.read(sample("vp9.webm"))
        XCTAssertEqual(vp9.video?.codec, .vp9)
        XCTAssertEqual(vp9.playableAudio.map(\.codec), [.opus])
        XCTAssertFalse(vp9.needsWebM)

        // macOS plays VP8 only in a WebM.
        let vp8 = try MatroskaReader.read(sample("vp8.webm"))
        XCTAssertEqual(vp8.video?.codec, .vp8)
        XCTAssertTrue(vp8.needsWebM)

        let flv = try FLVReader.read(sample("h264.flv"))
        XCTAssertEqual(flv.video?.codec, .h264)
        XCTAssertEqual(flv.video?.samples.count, 20)
        XCTAssertEqual(flv.playableAudio.map(\.codec), [.aac])
        // The file's own times begin later.
        XCTAssertEqual(flv.tracks.flatMap(\.samples).map(\.time).min(), 0)
        XCTAssertEqual(flv.duration, 2, accuracy: 0.06)
    }

    /// A download that stopped half way, and files that aren't what they are called.
    func testDamagedFiles() throws {
        for name in ["h264.mkv", "vp9.webm", "h264.flv"] {
            let whole = try Data(contentsOf: sample(name))
            let file = folder.appendingPathComponent(name)
            for length in stride(from: 0, to: whole.count, by: 97) {
                try whole.prefix(length).write(to: file)
                // Only that it comes back, and never points past the end.
                let index = try? name.hasSuffix("flv") ? FLVReader.read(file) : MatroskaReader.read(file)
                for track in index?.tracks ?? [] {
                    XCTAssertTrue(track.samples.allSatisfy { $0.offset >= 0 && $0.size >= 0 && $0.offset + Int64($0.size) <= Int64(length) }, "\(name) cut at \(length)")
                }
            }
            for seed in 0..<60 {
                var broken = whole
                for step in 0..<12 { broken[(seed * 7919 + step * 613) % whole.count] = UInt8(truncatingIfNeeded: seed &* 31 &+ step &* 57) }
                try broken.write(to: file)
                if let index = try? name.hasSuffix("flv") ? FLVReader.read(file) : MatroskaReader.read(file) {
                    _ = try? MP4Writer.header(for: index, file: FileWindow(file))
                }
            }
        }
        XCTAssertEqual(MediaIndex.scaled(7_200_000_000_000, by: 90_000, over: 1_000_000_000), 648_000_000)
        let text = folder.appendingPathComponent("text.mkv")
        try Data("not a video at all".utf8).write(to: text)
        XCTAssertThrowsError(try MatroskaReader.read(text)) { XCTAssertEqual($0 as? MediaIndex.Failure, .notThisFormat) }
    }

    // MARK: - Playing and cutting them

    /// The MP4 made of a header and the file's own bytes decodes, every frame of it. (AVFoundation
    /// has VP9 for WebKit only, so its frames are just counted.)
    func testHeaderMakesAnMP4() async throws {
        for (name, frames) in [("h264.mkv", 20), ("vp9.webm", 20), ("h264.flv", 20)] {
            let url = try sample(name)
            let index = try name.hasSuffix("flv") ? FLVReader.read(url) : MatroskaReader.read(url)
            let file = folder.appendingPathComponent(name + ".mp4")
            try (MP4Writer.header(for: index, file: FileWindow(url)) + Data(contentsOf: url)).write(to: file)
            let found = try await read(file, decoding: name.hasPrefix("h264"))
            // One more if the picture starts after the sound: the gap before it.
            XCTAssertTrue((frames...frames + 1).contains(found.count), "\(name): \(found.count)")
            XCTAssertEqual(found.duration, 2, accuracy: 0.15, name)
        }
    }

    func testClipStartsWhereAsked() async throws {
        let url = try sample("h264.mkv")
        let clip = folder.appendingPathComponent("clip.mp4")
        try MP4Writer.clip(MatroskaReader.read(url), span: 1.3...1.8, file: FileWindow(url), to: clip)
        let duration = try await AVURLAsset(url: clip).load(.duration).seconds
        XCTAssertEqual(duration, 0.5, accuracy: 0.06)
    }

    func testWebMClip() throws {
        let url = try sample("vp8.webm")
        let clip = folder.appendingPathComponent("clip.webm")
        try WebMWriter.clip(MatroskaReader.read(url), span: 1.3...1.8, file: FileWindow(url), to: clip)
        let index = try MatroskaReader.read(clip)
        let video = try XCTUnwrap(index.video)
        // It can only start at a key frame: the one at one second.
        XCTAssertEqual(video.samples.first?.isKey, true)
        XCTAssertEqual(video.samples.first?.time, 0)
        XCTAssertEqual(index.duration, 0.8, accuracy: 0.11)
    }

    private func read(_ url: URL, decoding: Bool) async throws -> (count: Int, duration: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: decoding ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] : nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var count = 0
        while let buffer = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(buffer) }
        XCTAssertEqual(reader.status, .completed, "\(String(describing: reader.error))")
        return (count, try await asset.load(.duration).seconds)
    }

    // MARK: - What counts as a video

    @MainActor
    func testFullScreenPlayerDetection() async throws {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        view.loadHTMLString("""
        <!doctype html><title>Players</title>
        <div id="player"><video style="position:fixed; inset:0; width:100vw; height:100vh"></video></div>
        <div id="article"><video width="80" height="45"></video></div>
        <iframe></iframe>
        """, baseURL: nil)
        try await settle("the players") { view.title == "Players" && !view.isLoading }
        // Simulate the element WebKit picked without taking over the screen.
        let kinds = try await view.evaluateJavaScript("""
        (() => {
          function kind(selector) {
            const root = document.querySelector(selector);
            Object.defineProperty(document, 'fullscreenElement', { configurable: true, value: root });
            return \(FullScreenVideo.playerScript);
          }
          const results = ['video', '#player', 'html', '#article', 'iframe'].map(kind);
          document.querySelector('video').style.visibility = 'hidden';
          return results.concat(kind('#player'));
        })()
        """) as? [String]
        XCTAssertEqual(kinds, ["video", "video", "video", "other", "frame", "other"])
    }

    func testVideoDetection() throws {
        let script = folder.appendingPathComponent("app.ts")
        try Data(String(repeating: "export const x = 1;\n", count: 60).utf8).write(to: script)
        XCTAssertFalse(VideoFormat.isVideo(script))
        var packets = Data(count: 188 * 4)
        for i in 0..<4 { packets[i * 188] = 0x47 }
        let stream = folder.appendingPathComponent("film.ts")
        try packets.write(to: stream)
        XCTAssertTrue(VideoFormat.isVideo(stream))

        XCTAssertTrue(VideoFormat.isVideo(URL(fileURLWithPath: "/tmp/Film.MKV")))
        XCTAssertTrue(VideoFormat.isVideo(URL(fileURLWithPath: "/tmp/film.webm")))
        XCTAssertFalse(VideoFormat.isVideo(URL(fileURLWithPath: "/tmp/notes.md")))
        XCTAssertFalse(VideoFormat.isVideo(URL(string: "https://example.com/film.mp4")!))

        func response(_ type: String) -> URLResponse {
            HTTPURLResponse(url: URL(string: "https://example.com/watch")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!
        }
        XCTAssertTrue(VideoFormat.isVideo(response("video/mp4")))
        XCTAssertTrue(VideoFormat.isVideo(response("application/vnd.apple.mpegurl")))
        XCTAssertFalse(VideoFormat.isVideo(response("text/html")))
        XCTAssertFalse(VideoFormat.isVideo(response("audio/mpeg")))
    }

    func testByteRanges() {
        XCTAssertEqual(VideoStream.range(nil, total: 100), 0..<100)
        XCTAssertEqual(VideoStream.range("bytes=0-1", total: 100), 0..<2)
        XCTAssertEqual(VideoStream.range("bytes=40-", total: 100), 40..<100)
        XCTAssertEqual(VideoStream.range("bytes=90-400", total: 100), 90..<100)
        XCTAssertEqual(VideoStream.range("bytes=-10", total: 100), 90..<100)
        for wrong in ["bytes=100-", "bytes=9-3", "bytes=x-", "items=0-1", "bytes=-0"] { XCTAssertNil(VideoStream.range(wrong, total: 100), wrong) }
    }

    func testSubtitlesBesideTheVideo() throws {
        let video = folder.appendingPathComponent("Film.mp4")
        try Data("1\r\n00:00:01,500 --> 00:00:02,000\r\nOne\r\n\r\n2\r\n01:00:00,000 --> 01:00:01,000\r\nTwo\r\n".utf8)
            .write(to: folder.appendingPathComponent("Film.en.srt"))
        try Data("WEBVTT\n\n00:03.000 --> 00:04.000 align:start\nThree\n".utf8).write(to: folder.appendingPathComponent("Film.vtt"))
        try Data("1\n00:00:01,000 --> 00:00:02,000\nNo\n".utf8).write(to: folder.appendingPathComponent("Films.srt"))
        let found = SubtitleFile.beside(video)
        XCTAssertEqual(found.map(\.language), ["en", ""])
        XCTAssertEqual(found.first?.cues, [.init(start: 1.5, end: 2, text: "One"), .init(start: 3600, end: 3601, text: "Two")])
        XCTAssertEqual(found.last?.cues, [.init(start: 3, end: 4, text: "Three")])
    }

    func testCaptionLookupPreservesFileOrderAcrossSeeks() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript(VideoPage.captionLookup)
        let lines = js.evaluateScript("""
        const first = captionLookup([[2, 3, 'Two'], [0, 6, 'Long'], [1, 2, 'One'], [2, 4, 'More'], [7, 8, 'Last']]);
        const other = captionLookup([[2, 3, 'Other']]);
        [first(0), first(1), first(2), other(2), first(3), first(5), first(6), first(7), first(8),
         first(2), first(-1), captionLookup([])(0)];
        """)
        XCTAssertNil(js.exception)
        XCTAssertEqual(lines?.toArray() as? [String], [
            "Long", "Long\nOne", "Two\nLong\nMore", "Other", "Long\nMore", "Long", "", "Last", "",
            "Two\nLong\nMore", "", "",
        ])
    }

    // MARK: - In a tab

    @MainActor
    func testVideoPageKeepsHistory() async throws {
        let video = folder.appendingPathComponent("<b>odd & \"name\".mkv")
        try FileManager.default.copyItem(at: sample("h264.mkv"), to: video)
        let notes = folder.appendingPathComponent("notes.html"), more = folder.appendingPathComponent("more.html")
        try Data("<title>notes</title>".utf8).write(to: notes)
        try Data("<title>more</title>".utf8).write(to: more)

        let state = BrowserState.makeIncognito()
        let tab = state.newTab(url: notes, select: true)
        defer { tab.tearDown() }
        let webView = tab.wake()
        try await settle("the first page") { tab.title == "notes" && !webView.isLoading }
        tab.load(video)
        try await settle("the video") { await self.isGivenItsVideo(webView) }
        XCTAssertNotNil(tab.video)
        XCTAssertEqual(tab.title, video.lastPathComponent)
        XCTAssertEqual(webView.url?.lastPathComponent, video.lastPathComponent)
        let shown = try await webView.evaluateJavaScript("document.querySelector('#title b').textContent") as? String
        XCTAssertEqual(shown, video.lastPathComponent)

        tab.load(more)
        try await settle("the last page") { tab.title == "more" && !webView.isLoading }
        XCTAssertNil(tab.video)
        tab.goBack()
        try await settle("the video again") { await self.isGivenItsVideo(webView) }
        XCTAssertNotNil(tab.video)
        XCTAssertEqual(webView.backForwardList.backList.count, 1)
        XCTAssertEqual(webView.backForwardList.forwardList.count, 1)
        tab.goForward()
        try await settle("the last page again") { tab.title == "more" }
    }

    /// WebKit doesn't load a video in a view that is in no window, so this is as far as it gets here.
    @MainActor
    private func isGivenItsVideo(_ webView: WKWebView) async -> Bool {
        let address = try? await webView.evaluateJavaScript("document.getElementById('video')?.src || ''") as? String
        return address?.hasPrefix("tuff-media://") == true
    }

    @MainActor
    private func settle(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<80 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Timed out waiting for \(what)")
    }
}
