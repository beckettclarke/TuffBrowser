import Foundation
#if os(Windows)
import WinSDK
#endif

// How the Windows app talks to the core: one JSON object a line, over the pipes the app started it with.
//
//   app → core   {"id": 7, "method": "history.search", "params": {…}}
//   core → app   {"id": 7, "result": …}   or   {"id": 7, "error": "…"}
//   core → app   {"event": "history.removed", "data": {…}}
//
// Requests are handled on the main thread, in the order they came; one that has to wait doesn't hold up the rest.
// Nothing else may write to standard output: `print` goes to standard error once `run` has started.

/// Something a request asked for that can't be done, in words for the app's log.
struct CoreError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A value that may be missing, as JSON has it.
func json(_ value: Any?) -> Any { value ?? NSNull() }

/// A request's parameters.
struct Params {
    let values: [String: Any]

    subscript(_ name: String) -> Any? {
        let value = values[name]
        return value is NSNull ? nil : value
    }

    func string(_ name: String) throws -> String {
        guard let value = self[name] as? String else { throw CoreError("“\(name)” is missing") }
        return value
    }

    func text(_ name: String, or other: String = "") -> String { self[name] as? String ?? other }
    func int(_ name: String, or other: Int) -> Int { (self[name] as? NSNumber)?.intValue ?? other }
    func double(_ name: String) -> Double? { (self[name] as? NSNumber)?.doubleValue }
    func bool(_ name: String, or other: Bool = false) -> Bool { (self[name] as? NSNumber)?.boolValue ?? other }
    func strings(_ name: String) -> [String] { self[name] as? [String] ?? [] }
    func objects(_ name: String) -> [[String: Any]] { self[name] as? [[String: Any]] ?? [] }

    func url(_ name: String) throws -> URL {
        guard let url = URL(string: try string(name)) else { throw CoreError("“\(name)” isn’t an address") }
        return url
    }

    func uuid(_ name: String) throws -> UUID {
        guard let id = UUID(uuidString: try string(name)) else { throw CoreError("“\(name)” isn’t an ID") }
        return id
    }

    func optionalUUID(_ name: String) -> UUID? { (self[name] as? String).flatMap(UUID.init(uuidString:)) }
    /// Dates cross the pipe as seconds since 1970.
    func date(_ name: String) -> Date? { double(name).map(Date.init(timeIntervalSince1970:)) }
}

/// Lines to the app, one at a time whichever thread they come from.
enum CoreEvents {
    private static let lock = NSLock()
    /// Where lines go; tests put their own here.
    nonisolated(unsafe) static var write: ((Data) -> Void)?

    static func send(_ name: String, _ data: [String: Any] = [:]) { line(["event": name, "data": data]) }

    static func line(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            NSLog("tuff-core: a message couldn’t be written as JSON: \(object.keys.sorted())")
            // The app is waiting for this answer, so it gets one.
            if let id = object["id"] { line(["id": id, "error": "The answer couldn’t be written as JSON"]) }
            return
        }
        data.append(0x0A)
        lock.withLock { write?(data) }
    }
}

/// Look for newlines only in the latest read. A large request can span hundreds of reads.
struct RequestLines {
    private static let newline = Data([0x0A])
    private var partial = Data()

    mutating func append(_ chunk: Data, emit: (Data) -> Void) {
        var start = chunk.startIndex
        while let end = chunk.range(of: Self.newline, in: start..<chunk.endIndex) {
            partial.append(chunk[start..<end.lowerBound])
            emit(partial)
            partial = Data()
            start = end.upperBound
        }
        if start < chunk.endIndex { partial.append(chunk[start...]) }
    }
}

@MainActor
public enum CoreServer {
    typealias Handler = @MainActor (Params) async throws -> Any?

    /// The process that only has the torrent client (TorrentHandlers.swift).
    private nonisolated static let isTorrents = CommandLine.arguments.contains("--torrents")

    static var handlers: [String: Handler] = {
        #if os(Windows)
        if isTorrents { return CoreHandlers.torrents }
        #endif
        var all: [String: Handler] = [:]
        for group in [CoreHandlers.basics, CoreHandlers.search, CoreHandlers.history, CoreHandlers.bookmarks,
                      CoreHandlers.passwords, CoreHandlers.sync, CoreHandlers.filters, CoreHandlers.imports, CoreHandlers.autofill, CoreHandlers.reader, CoreHandlers.backup, CoreHandlers.viewers, CoreHandlers.extensions] {
            all.merge(group) { _, new in new }
        }
        return all
    }()

    /// Reads requests until the app closes the pipe, then saves and leaves.
    public nonisolated static func run() -> Never {
        PublicSuffix.listFile = PublicSuffix.listFile ?? CommandLine.arguments.first.map {
            URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("public_suffix_list.dat")
        }
        #if !canImport(Darwin)
        MozillaAccount.deviceName = "Tuff on " + (ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? "PC")
        MozillaAccount.deviceType = "desktop"
        #endif
        let output = takeOverOutput()
        // The app may already be gone. That mustn’t stop the core here, before it has saved.
        CoreEvents.write = { try? output.write(contentsOf: $0) }
        let reader = Thread {
            var lines = RequestLines()
            let input = FileHandle.standardInput
            while true {
                let chunk = input.availableData
                if chunk.isEmpty { break }
                lines.append(chunk) { line in
                    DispatchQueue.main.async { MainActor.assumeIsolated { receive(line) } }
                }
            }
            // The app is gone, or is quitting and has said all it had to.
            DispatchQueue.main.async { MainActor.assumeIsolated { save(); exit(0) } }
        }
        reader.stackSize = 1 << 20
        if !isTorrents { MainActor.assumeIsolated { CoreHandlers.noticeRestore() } }
        reader.start()
        CoreEvents.send("ready", ["version": 1])
        RunLoop.main.run()
        dispatchMain()
    }

    private static func save() {
        #if os(Windows)
        // Trackers are told, and what's in memory is written.
        if isTorrents { TorrentSession.shared.shutdown(); return }
        #endif
        CoreHandlers.saveEverything()
    }

    /// Standard output is the app's pipe, so anything that prints is sent to standard error instead.
    private nonisolated static func takeOverOutput() -> FileHandle {
        #if os(Windows)
        let mine = _dup(1)
        _ = _dup2(2, 1)
        _ = _setmode(mine, _O_BINARY)
        _ = _setmode(0, _O_BINARY)
        #else
        let mine = dup(1)
        _ = dup2(2, 1)
        #endif
        return FileHandle(fileDescriptor: mine, closeOnDealloc: false)
    }

    static func receive(_ line: Data) {
        guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let method = request["method"] as? String else {
            NSLog("tuff-core: a line that isn’t a request")
            return
        }
        let id = request["id"]
        let params = Params(values: request["params"] as? [String: Any] ?? [:])
        Task { @MainActor in
            let answer = await answer(method, params)
            guard let id else { return }  // The app doesn't want to know.
            CoreEvents.line(answer.merging(["id": id]) { $1 })
        }
    }

    static func answer(_ method: String, _ params: Params) async -> [String: Any] {
        guard let handler = handlers[method] else { return ["error": "There’s no “\(method)”"] }
        do {
            return ["result": json(try await handler(params))]
        } catch {
            NSLog("tuff-core: \(method): \(error.localizedDescription)")
            return ["error": error.localizedDescription]
        }
    }
}
