import AVFoundation
import WebKit

/// Saves part of a video to a file of its own, frames copied as they are.
enum VideoClip {
    enum Failure: LocalizedError {
        case unsupported, download
        var errorDescription: String? {
            switch self {
            case .unsupported: "This kind of video can’t be cut."
            case .download: "The video couldn’t be downloaded."
            }
        }
    }

    /// Writes the clip to a temporary file; the caller moves it into place.
    @MainActor
    static func make(from source: VideoSource, span: ClosedRange<Double>, in webView: WKWebView) async throws -> URL {
        if let index = source.index { return try await cut(index, of: source.url, span: span) }
        guard !source.isPlaylist else { throw Failure.unsupported }
        if source.isLocal { return try await export(AVURLAsset(url: source.url), span: span, name: source.name) }
        if source.mimeType.contains("webm") || source.mimeType.contains("matroska") {
            // Its frames can only be found by reading all of it.
            let file = try await VideoFetch.run(source.url, in: webView)
            defer { try? FileManager.default.removeItem(at: file) }
            let index = try await Task.detached { try MatroskaReader.read(file) }.value
            return try await cut(index, of: file, span: span)
        }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let asset = AVURLAsset(url: source.url, options: [AVURLAssetHTTPCookiesKey: FaviconStore.cookies(cookies, for: source.url)])
        do {
            return try await export(asset, span: span, name: source.name)
        } catch {
            // AVFoundation can't reach everything WebKit can: plain http, a site behind the tab's proxy.
            let file = try await VideoFetch.run(source.url, in: webView)
            defer { try? FileManager.default.removeItem(at: file) }
            // It goes by the name, too, for what kind of file it is.
            let fetched = AVURLAsset(url: file, options: [AVURLAssetOverrideMIMETypeKey: source.mimeType])
            return try await export(fetched, span: span, name: source.name)
        }
    }

    private static func cut(_ index: MediaIndex, of url: URL, span: ClosedRange<Double>) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let isWebM = index.needsWebM
            let file = try FileWindow(url)
            let out = temporary(isWebM ? "webm" : "mp4")
            if isWebM { try WebMWriter.clip(index, span: span, file: file, to: out) } else { try MP4Writer.clip(index, span: span, file: file, to: out) }
            return out
        }.value
    }

    private static func export(_ asset: AVURLAsset, span: ClosedRange<Double>, name: String) async throws -> URL {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { throw Failure.unsupported }
        let types = session.supportedFileTypes
        // As the video was, else whichever holds what is in it (ProRes only goes in a MOV).
        let own: AVFileType = ["mov", "qt"].contains((name as NSString).pathExtension.lowercased()) ? .mov : .mp4
        guard let type = [own, .mp4, .mov].first(where: types.contains) else { throw Failure.unsupported }
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: span.lowerBound, preferredTimescale: 90_000), end: CMTime(seconds: span.upperBound, preferredTimescale: 90_000)
        )
        let out = temporary(type == .mov ? "mov" : "mp4")
        try await session.export(to: out, as: type)
        return out
    }

    private static func temporary(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tuff-clip-\(UUID().uuidString).\(ext)")
    }

    /// `Film (0.12-1.05).mp4`.
    static func filename(for source: VideoSource, span: ClosedRange<Double>, ext: String) -> String {
        func stamp(_ seconds: Double) -> String {
            let s = Int(seconds)
            return s >= 3600 ? String(format: "%d.%02d.%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d.%02d", s / 60, s % 60)
        }
        let base = (source.name as NSString).deletingPathExtension
        return "\(base.isEmpty ? "Video" : base) (\(stamp(span.lowerBound))-\(stamp(span.upperBound))).\(ext)"
    }
}

/// Downloads a video to a temporary file as the tab would: its cookies, its proxy.
@MainActor
private final class VideoFetch: NSObject, WKDownloadDelegate {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("tuff-video-\(UUID().uuidString)")
    private var continuation: CheckedContinuation<URL, Error>?
    private static var running: Set<VideoFetch> = []

    static func run(_ url: URL, in webView: WKWebView) async throws -> URL {
        let fetch = VideoFetch()
        running.insert(fetch)
        defer { running.remove(fetch) }
        return try await withCheckedThrowingContinuation { continuation in
            fetch.continuation = continuation
            webView.startDownload(using: URLRequest(url: url)) { $0.delegate = fetch }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? { file }

    func downloadDidFinish(_ download: WKDownload) {
        continuation?.resume(returning: file)
        continuation = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        try? FileManager.default.removeItem(at: file)
        continuation?.resume(throwing: VideoClip.Failure.download)
        continuation = nil
    }
}
