import BackgroundTasks
import UIKit

/// Lets iOS fetch the rest of a download while Tuff isn't running: an app's own connections stop then, those of a
/// background session don't. Each unfinished range of the multi-connection engine's becomes one request, and is written
/// into the partial file as it arrives.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloads()

    /// Tells iOS that everything it woke Tuff for has been dealt with.
    @MainActor var finished: (() -> Void)?
    /// Bytes each request has brought, by download.
    @MainActor private var progress: [UUID: [Int: Int64]] = [:]
    @MainActor private var base: [UUID: Int64] = [:]

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: (Bundle.main.bundleIdentifier ?? "Tuff") + ".downloads")
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Makes the session again, whose events iOS has been keeping.
    func connect() { _ = session }

    /// False if what's left can't be asked for.
    @MainActor
    func fetchRest(of item: Download) -> Bool {
        guard let state = item.transferState, state.acceptsRanges, state.total > 0 else { return false }
        let left = state.segments.filter { !$0.done && $0.end != .max }
        guard !left.isEmpty else { return false }
        base[item.id] = item.received
        progress[item.id] = [:]
        for segment in left {
            var request = URLRequest(url: state.url)
            for (name, value) in state.headers { request.setValue(value, forHTTPHeaderField: name) }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(segment.pos)-\(segment.end - 1)", forHTTPHeaderField: "Range")
            if let validator = state.etag.flatMap({ $0.hasPrefix("W/") ? nil : $0 }) ?? state.lastModified {
                request.setValue(validator, forHTTPHeaderField: "If-Range")
            }
            let task = session.downloadTask(with: request)
            task.taskDescription = Piece(item: item.id, start: segment.pos, end: segment.end, total: state.total).text
            task.resume()
        }
        return true
    }

    @MainActor
    func cancel(_ item: Download) {
        guard item.handedOver else { return }
        item.handedOver = false
        end(item.id) {}
    }

    /// Tuff is open again. What iOS has hardly begun goes back to the engine, which is quicker; the rest it may finish.
    @MainActor
    func takeBack(_ items: [Download]) {
        guard !items.isEmpty else { return }
        session.getAllTasks { tasks in
            let bytes = tasks.reduce(into: [UUID: Int64]()) { sums, task in
                if let piece = Piece(task.taskDescription) { sums[piece.item, default: 0] += task.countOfBytesReceived }
            }
            DispatchQueue.main.async {
                for item in items where item.handedOver && bytes[item.id, default: 0] < 8 << 20 {
                    self.end(item.id) { Downloads.shared.backgroundEnded(item) }
                }
            }
        }
    }

    @MainActor
    private func end(_ id: UUID, then done: @escaping @MainActor () -> Void) {
        progress[id] = nil
        session.getAllTasks { tasks in
            for task in tasks where Piece(task.taskDescription)?.item == id { task.cancel() }
            DispatchQueue.main.async(execute: done)
        }
    }

    /// Which part of which download a request is for, kept in its description: Tuff may have been started again since.
    private struct Piece {
        var item: UUID
        var start: Int64
        var end: Int64
        var total: Int64

        var text: String { "\(item.uuidString) \(start) \(end) \(total)" }

        init(item: UUID, start: Int64, end: Int64, total: Int64) {
            (self.item, self.start, self.end, self.total) = (item, start, end, total)
        }

        init?(_ text: String?) {
            let parts = (text ?? "").split(separator: " ")
            guard parts.count == 4, let item = UUID(uuidString: String(parts[0])), let start = Int64(parts[1]), let end = Int64(parts[2]),
                  let total = Int64(parts[3]) else { return nil }
            self.init(item: item, start: start, end: end, total: total)
        }
    }

    // MARK: From iOS, on the session's queue

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask, didWriteData written: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let piece = Piece(task.taskDescription) else { return }
        let id = task.taskIdentifier
        DispatchQueue.main.async {
            guard let item = Downloads.shared.items.first(where: { $0.id == piece.item }), item.handedOver, self.progress[piece.item] != nil else { return }
            self.progress[piece.item]?[id] = totalBytesWritten
            item.received = self.base[piece.item, default: 0] + (self.progress[piece.item]?.values.reduce(0, +) ?? 0)
        }
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let piece = Piece(task.taskDescription), let http = task.response as? HTTPURLResponse, http.statusCode == 206,
              let range = http.value(forHTTPHeaderField: "Content-Range").flatMap(HTTPTransfer.contentRange),
              range.start == piece.start, range.total == piece.total else { return }
        // The file is gone once this returns.
        let part = DispatchQueue.main.sync { MainActor.assumeIsolated { Downloads.partsFolder } }.appendingPathComponent(piece.item.uuidString)
        guard let written = try? Self.copy(location, into: part, at: piece.start) else { return }
        DispatchQueue.main.async {
            guard let item = Downloads.shared.items.first(where: { $0.id == piece.item }),
                  let index = item.transferState?.segments.firstIndex(where: { $0.pos == piece.start && $0.end == piece.end }) else { return }
            item.transferState?.segments[index].pos = min(piece.end, piece.start + written)
            Downloads.shared.changed()
        }
    }

    static func copy(_ source: URL, into part: URL, at offset: Int64) throws -> Int64 {
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: part)
        defer {
            try? input.close()
            try? output.close()
        }
        try output.seek(toOffset: UInt64(offset))
        var written: Int64 = 0
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
            written += Int64(chunk.count)
        }
        try output.synchronize()
        return written
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let piece = Piece(task.taskDescription) else { return }
        session.getAllTasks { tasks in
            let more = tasks.contains { $0 !== task && $0.state != .completed && Piece($0.taskDescription)?.item == piece.item }
            guard !more else { return }
            DispatchQueue.main.async {
                self.progress[piece.item] = nil
                guard let item = Downloads.shared.items.first(where: { $0.id == piece.item }), item.handedOver else { return }
                Downloads.shared.backgroundEnded(item)
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Downloads.shared.saveNow()
            self.finished?()
            self.finished = nil
        }
    }
}

/// Asks iOS to let Tuff go on by itself with a long download once it's left, on all its connections. iOS shows it on
/// the Lock Screen while it does.
@MainActor
enum LongDownloads {
    private static let identifier = (Bundle.main.bundleIdentifier ?? "Tuff") + ".downloads"
    private static var task: BGContinuedProcessingTask?
    private static var asked = false
    static var isRunning: Bool { task != nil }

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                begin(task)
            }
        }
    }

    /// iOS only takes this while Tuff is open, so it's asked as the download starts. Not for one that will be done in a moment.
    static func ask(for item: Download) {
        guard task == nil, !asked, item.total - item.received > 25 << 20, UIApplication.shared.applicationState != .background else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "Downloading", subtitle: item.isPrivate ? "" : item.name)
        request.strategy = .fail
        asked = (try? BGTaskScheduler.shared.submit(request)) != nil
    }

    private static func begin(_ task: BGContinuedProcessingTask) {
        asked = false
        self.task = task
        task.expirationHandler = {
            DispatchQueue.main.async {
                // Stopped by iOS, or by the user where iOS shows it.
                if UIApplication.shared.applicationState == .background {
                    for item in Downloads.shared.running where item.transfer != nil { Downloads.shared.suspend(item) }
                    Downloads.shared.saveNow()
                }
                end(success: false)
            }
        }
        report()
    }

    private static func end(success: Bool) {
        task?.setTaskCompleted(success: success)
        task = nil
    }

    static func report() {
        guard let task else { return }
        let running = Downloads.shared.running.filter { $0.total > 0 }
        guard let first = running.first else { return end(success: true) }
        task.progress.totalUnitCount = running.reduce(0) { $0 + $1.total }
        task.progress.completedUnitCount = running.reduce(0) { $0 + $1.received }
        task.updateTitle(running.count == 1 ? "Downloading" : "Downloading \(running.count) files",
                         subtitle: running.count == 1 && !first.isPrivate ? first.name : "")
    }
}
