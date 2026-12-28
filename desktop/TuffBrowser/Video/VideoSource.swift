import AVFoundation
import UniformTypeIdentifiers
import WebKit

/// The kinds of video Tuff's own page plays (`VideoPage`).
enum VideoFormat {
    /// What macOS plays from the file as it is.
    private static let direct: [String: String] = [
        "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "qt": "video/quicktime",
        "3gp": "video/3gpp", "3g2": "video/3gpp2", "ts": "video/mp2t", "mts": "video/mp2t", "m2ts": "video/mp2t",
    ]
    /// Files whose frames macOS plays once Tuff has found them (`MediaIndex`).
    private static let indexed: Set<String> = ["mkv", "webm", "mk3d", "flv", "f4v"]
    /// Files with no decoder on macOS: the page says so and offers the app that opens them.
    private static let foreign: Set<String> = ["avi", "wmv", "asf", "mpg", "mpeg", "m1v", "m2v", "vob", "ogv", "ogm", "divx", "rm", "rmvb"]

    static let extensions = Set(direct.keys).union(indexed).union(foreign)
    static var contentTypes: [UTType] { extensions.sorted().compactMap { UTType(filenameExtension: $0) } }

    static func isVideo(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        // TypeScript files end in .ts too: a transport stream's packets each start with 0x47.
        if ext == "ts" || ext == "mts" { return isTransportStream(url) }
        return extensions.contains(ext)
    }

    private static func isTransportStream(_ url: URL) -> Bool {
        guard let file = try? FileWindow(url), file.size > 192 * 2 else { return false }
        return file.byte(0) == 0x47 && file.byte(188) == 0x47 || file.byte(4) == 0x47 && file.byte(196) == 0x47
    }

    static func mimeType(_ ext: String) -> String { direct[ext] ?? "video/webm" }
    static func isDirect(_ ext: String) -> Bool { direct[ext] != nil }
    static func isIndexed(_ ext: String) -> Bool { indexed.contains(ext) }

    /// Whether a page's response is a video for Tuff's page. A playlist (HLS) is one too.
    static func isVideo(_ response: URLResponse) -> Bool {
        guard let scheme = response.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        let type = response.mimeType?.lowercased() ?? ""
        return type.hasPrefix("video/") || isPlaylist(type)
    }

    static func isPlaylist(_ type: String) -> Bool {
        ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(type)
    }

    static let favicon: NSImage = {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [.systemPink]))
        return NSImage(systemSymbolName: "film", accessibilityDescription: "Video")?.withSymbolConfiguration(config) ?? NSImage()
    }()
}

/// The video a tab shows on Tuff's page: a file on this Mac, or one on a website.
///
/// WebKit lets a page read only its own site, and a page of Tuff's standing in for a file has none.
/// So a file is played from `tuff-media://<token>/`, which `VideoStream` answers with that file's
/// bytes alone. A video on a website is played from its own address, cookies and all.
final class VideoSource {
    /// What the page needs to know once the file has been looked at.
    struct Details {
        var frameRate: Double?
        /// In seconds, if it had to be worked out.
        var duration: Double?
        var subtitles: [MediaIndex.Subtitles] = []
        var note: String?
        /// Why it can't be played.
        var problem: String?
    }

    /// Part of the page's address and of its messages: nothing else can ask for the file.
    let token = UUID().uuidString.lowercased()
    let url: URL
    let name: String
    let isPlaylist: Bool
    private(set) var size: Int64
    private(set) var details = Details()
    private(set) var index: MediaIndex?
    /// What goes in front of the file's bytes to make it an MP4 (`MP4Writer.header`).
    private(set) var header = Data()
    private(set) var mimeType: String
    private var waiting: [() -> Void]? = []
    private let stopped = Flag()
    private static let queue = DispatchQueue(label: "tuff.video-source", qos: .userInitiated, attributes: .concurrent)

    /// Set from the main thread, read by the one reading the file.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    var isLocal: Bool { url.isFileURL }
    var address: String { isLocal ? "\(VideoStream.scheme)://\(token)/video" : url.absoluteString }
    /// The whole of what `address` serves.
    var servedSize: Int64 { Int64(header.count) + size }

    init(url: URL, response: URLResponse? = nil) {
        self.url = url
        let suggested = response?.suggestedFilename.flatMap { $0 == "Unknown" ? nil : $0 }
        let last = url.lastPathComponent
        name = url.isFileURL ? last : (last.contains(".") ? last.removingPercentEncoding ?? last : suggested ?? last)
        size = max(0, response?.expectedContentLength ?? 0)
        mimeType = response?.mimeType?.lowercased() ?? VideoFormat.mimeType(url.pathExtension.lowercased())
        isPlaylist = VideoFormat.isPlaylist(mimeType)
        if isPlaylist { size = 0 }
        guard url.isFileURL else { waiting = nil; return }
        Self.queue.async { [weak self, stopped] in
            let found = Self.examine(url, stopped: stopped)
            DispatchQueue.main.async {
                guard let self else { return }
                (self.details, self.index, self.header, self.size) = (found.details, found.index, found.header, found.size)
                if let type = found.mimeType { self.mimeType = type }
                let ready = self.waiting ?? []
                self.waiting = nil
                ready.forEach { $0() }
            }
        }
    }

    deinit { stopped.set() }

    /// Calls back once the file has been looked at (at once, if it has).
    func whenReady(_ run: @escaping () -> Void) {
        if waiting == nil { run() } else { waiting?.append(run) }
    }

    private struct Found { var details = Details(), index: MediaIndex?, header = Data(), size: Int64 = 0, mimeType: String? }

    private static func examine(_ url: URL, stopped: Flag) -> Found {
        var found = Found()
        let ext = url.pathExtension.lowercased()
        do {
            let file = try FileWindow(url)
            found.size = file.size
            if VideoFormat.isIndexed(ext) {
                try index(url, ext: ext, file: file, into: &found, stopped: stopped)
            } else if VideoFormat.isDirect(ext) {
                found.details.frameRate = frameRate(of: url)
            } else {
                found.details.problem = "macOS can’t play \(ext.uppercased()) videos."
            }
        } catch MediaIndex.Failure.notThisFormat {
            // Named wrongly: often an MP4 called .flv or .mkv.
            found.mimeType = "video/mp4"
            found.details.frameRate = frameRate(of: url)
        } catch {
            found.details.problem = "The file is damaged or can’t be read."
        }
        if found.details.problem == nil { found.details.subtitles += SubtitleFile.beside(url) }
        return found
    }

    private static func index(_ url: URL, ext: String, file: FileWindow, into found: inout Found, stopped: Flag) throws {
        let index = ext == "flv" || ext == "f4v"
            ? try FLVReader.read(url, isCancelled: { stopped.isSet })
            : try MatroskaReader.read(url, isCancelled: { stopped.isSet })
        found.index = index
        found.details.duration = index.duration
        found.details.frameRate = index.frameRate
        found.details.subtitles = index.subtitles
        guard let video = index.video else {
            let name = index.tracks.first { $0.kind == .video }?.codecName ?? ""
            found.details.problem = name.isEmpty ? "There’s no video in this file." : "macOS can’t play its video (\(codecTitle(name)))."
            return
        }
        let sounds = index.tracks.filter { $0.kind == .audio && !$0.samples.isEmpty }
        if index.needsWebM {
            found.mimeType = "video/webm"
        } else if video.codec.fitsMP4 {
            found.header = try MP4Writer.header(for: index, file: file)
            found.mimeType = "video/mp4"
            if index.playableAudio.isEmpty, let sound = sounds.first {
                found.details.note = "No sound: macOS can’t play \(codecTitle(sound.codecName))"
            }
        } else {
            found.details.problem = "macOS can’t play its video (\(codecTitle(video.codecName)))."
        }
    }

    /// A Matroska codec ID as people know it.
    static func codecTitle(_ id: String) -> String {
        let known = [
            "V_MPEG4/ISO/ASP": "MPEG-4 Visual", "V_MPEG4/ISO/SP": "MPEG-4 Visual", "V_MS/VFW/FOURCC": "an old Windows format",
            "V_MPEG1": "MPEG-1", "V_MPEG2": "MPEG-2", "V_THEORA": "Theora", "A_TRUEHD": "Dolby TrueHD", "A_MPEG/L2": "MP2",
            "A_PCM/INT/LIT": "PCM sound", "A_PCM/FLOAT/IEEE": "PCM sound", "A_VORBIS": "Vorbis", "V_MPEG4/ISO/AVC": "H.264", "V_MPEGH/ISO/HEVC": "HEVC",
        ]
        if let title = known[id] { return title }
        if id.hasPrefix("A_DTS") { return "DTS" }
        return id.replacingOccurrences(of: #"^[VA]_"#, with: "", options: .regularExpression)
    }

    private static func frameRate(of url: URL) -> Double? {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var rate: Double?
        Task.detached {
            let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
            rate = (try? await track?.load(.nominalFrameRate)).map(Double.init)
            done.signal()
        }
        // Only for the frame counter: the page measures it when this takes too long.
        return done.wait(timeout: .now() + 2) == .success ? rate.flatMap(MediaIndex.tidyRate) : nil
    }
}

/// Subtitles in a file of their own beside the video: `Film.srt`, `Film.en.vtt`.
enum SubtitleFile {
    static func beside(_ video: URL) -> [MediaIndex.Subtitles] {
        let base = video.deletingPathExtension().lastPathComponent
        let folder = video.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().compactMap { name in
            let ext = (name as NSString).pathExtension.lowercased()
            guard ext == "srt" || ext == "vtt", name.hasPrefix(base + "."),
                  let data = try? Data(contentsOf: folder.appendingPathComponent(name)), data.count < 8 << 20 else { return nil }
            let cues = parse(MarkdownRenderer.decodeText(data, textEncodingName: nil))
            let label = String((name as NSString).deletingPathExtension.dropFirst(base.count + 1))
            return cues.isEmpty ? nil : .init(language: label, name: "", isDefault: false, cues: cues)
        }
    }

    static func parse(_ text: String) -> [MediaIndex.Cue] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return lines.components(separatedBy: "\n\n").compactMap { block in
            let rows = block.split(separator: "\n").map(String.init)
            guard let at = rows.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let ends = rows[at].components(separatedBy: "-->")
            guard ends.count == 2, let start = seconds(ends[0]), let end = seconds(ends[1]), end > start else { return nil }
            let words = MatroskaReader.subtitleText(rows[(at + 1)...].joined(separator: "\n"), styled: false)
            return words.isEmpty ? nil : .init(start: start, end: end, text: words)
        }
    }

    /// `01:02:03,450` or `02:03.450`, with settings after it in a `.vtt`.
    private static func seconds(_ text: String) -> Double? {
        guard let stamp = text.split(separator: " ").first else { return nil }
        let parts = stamp.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }
}

/// Answers `tuff-media://<token>/` with the bytes of the file behind that token.
final class VideoStream: NSObject, WKURLSchemeHandler {
    static let scheme = "tuff-media"
    static let shared = VideoStream()
    private let sources = NSMapTable<NSString, VideoSource>.strongToWeakObjects()
    private var active: [ObjectIdentifier: VideoSource.Flag] = [:]
    private let queue = DispatchQueue(label: "tuff.video-stream", qos: .userInitiated, attributes: .concurrent)
    private static let chunk = 1 << 20

    func add(_ source: VideoSource) { sources.setObject(source, forKey: source.token as NSString) }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let token = url.host(percentEncoded: false),
              let source = sources.object(forKey: token as NSString), source.isLocal,
              (webView as? TuffWebView)?.tab?.owns(source) == true else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let id = ObjectIdentifier(task)
        let stopped = VideoSource.Flag()
        active[id] = stopped
        source.whenReady { [weak self] in
            guard let self, !stopped.isSet else { return }
            self.answer(task, id: id, url: url, source: source, stopped: stopped)
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        active.removeValue(forKey: ObjectIdentifier(task))?.set()
    }

    private func answer(_ task: WKURLSchemeTask, id: ObjectIdentifier, url: URL, source: VideoSource, stopped: VideoSource.Flag) {
        let total = source.servedSize
        let asked = task.request.value(forHTTPHeaderField: "Range")
        guard total > 0, let file = try? FileWindow(source.url), let range = Self.range(asked, total: total) else {
            active[id] = nil
            task.didFailWithError(URLError(.cannotOpenFile))
            return
        }
        var headers = [
            "Content-Type": source.mimeType, "Accept-Ranges": "bytes", "Content-Length": String(range.count),
            // The page has no site of its own, so it may only draw the frames if told it can.
            "Access-Control-Allow-Origin": "*", "Cache-Control": "no-store",
        ]
        if asked != nil { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)" }
        guard let response = HTTPURLResponse(url: url, statusCode: asked == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        task.didReceive(response)
        send(range, to: task, id: id, header: source.header, file: file, stopped: stopped)
    }

    /// A piece at a time, each read off the main thread once the last has been handed over.
    private func send(_ range: Range<Int64>, to task: WKURLSchemeTask, id: ObjectIdentifier, header: Data, file: FileWindow, stopped: VideoSource.Flag) {
        queue.async {
            let end = min(range.upperBound, range.lowerBound + Int64(Self.chunk))
            let front = Int64(header.count)
            var data: Data? = Data()
            if range.lowerBound < front { data = header.subdata(in: Int(range.lowerBound)..<Int(min(end, front))) }
            if end > front {
                let from = max(0, range.lowerBound - front)
                if let rest = file.data(from, Int(end - front - from)) { data?.append(rest) } else { data = nil }
            }
            DispatchQueue.main.async {
                // WebKit throws if a task it has stopped is answered.
                guard !stopped.isSet else { return }
                guard let data else {
                    self.active[id] = nil
                    task.didFailWithError(URLError(.cannotOpenFile))
                    return
                }
                task.didReceive(data)
                if end >= range.upperBound {
                    self.active[id] = nil
                    task.didFinish()
                } else {
                    self.send(end..<range.upperBound, to: task, id: id, header: header, file: file, stopped: stopped)
                }
            }
        }
    }

    /// `bytes=0-99`, `bytes=100-` or `bytes=-100`; all of it when nothing is asked for.
    static func range(_ header: String?, total: Int64) -> Range<Int64>? {
        guard let header else { return 0..<total }
        guard header.hasPrefix("bytes=") else { return nil }
        let ends = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty { return Int64(ends[1]).flatMap { $0 > 0 ? max(0, total - $0)..<total : nil } }
        guard let first = Int64(ends[0]), first >= 0, first < total else { return nil }
        let last = Int64(ends[1]).map { min($0, total - 1) } ?? total - 1
        return last >= first ? first..<(last + 1) : nil
    }
}
