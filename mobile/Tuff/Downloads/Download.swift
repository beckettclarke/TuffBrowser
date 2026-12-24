import Foundation
import Observation
import WebKit

/// One file on its way in, or that has arrived.
@MainActor
@Observable
final class Download: Identifiable {
    enum State: Codable, Equatable { case running, paused, finished, failed(String) }

    let id: UUID
    /// The file's name in Tuff's folder.
    var name: String
    var url: URL?
    let started: Date
    var state = State.running
    /// -1 while the server hasn't said.
    var total: Int64 = -1
    var received: Int64 = 0
    var bytesPerSecond: Double = 0
    var connections = 0
    /// Not in the list on disk, though the file stays.
    let isPrivate: Bool
    let profileID: UUID?

    /// The multi-connection engine's place in it, when that's what fetches it.
    @ObservationIgnored var transferState: HTTPTransfer.State?
    @ObservationIgnored var transfer: HTTPTransfer?
    /// iOS is fetching what's left of it while Tuff is away (`BackgroundDownloads`).
    @ObservationIgnored var handedOver = false
    /// It stopped because Tuff was left, not because anyone said so: it goes on when Tuff is back.
    @ObservationIgnored var interrupted = false

    @ObservationIgnored var webKit: WKDownload?
    @ObservationIgnored var resumeData: Data?
    @ObservationIgnored var progress: NSKeyValueObservation?
    /// WebKit's download, waiting for the engine to show that it can take over.
    @ObservationIgnored var waitingWebKit: (download: WKDownload, carryOn: @MainActor (Bool) -> Void)?
    /// What signs its requests in.
    @ObservationIgnored var store: WKWebsiteDataStore?
    @ObservationIgnored var lastReceived: Int64 = 0
    /// Counts the starts, so one that was called off while waiting for its cookies is dropped.
    @ObservationIgnored var starts = 0
    /// What extensions know it by (`ExtensionDownloads`). An Incognito one has none.
    @ObservationIgnored var number: Int?
    /// The name an extension asked for, and whether a file that has it goes.
    @ObservationIgnored var askedName: String?
    @ObservationIgnored var replacesFile = false

    init(name: String, url: URL?, isPrivate: Bool, profileID: UUID?, store: WKWebsiteDataStore?) {
        id = UUID()
        started = Date()
        self.name = name
        self.url = url
        self.isPrivate = isPrivate
        self.profileID = profileID
        self.store = store
    }

    var file: URL { Downloads.folder.appendingPathComponent(name) }
    /// Where it's written until it's all there.
    var partFile: URL { Downloads.partsFolder.appendingPathComponent(id.uuidString) }
    var category: String { DownloadRequest.category(ofExtension: (name as NSString).pathExtension) }
    var fraction: Double? { total > 0 ? min(1, Double(received) / Double(total)) : nil }
    var isUnfinished: Bool { state != .finished }

    /// As `downloads.json` has it.
    struct Record: Codable {
        var id: UUID
        var name: String
        var url: URL?
        var started: Date
        var state: State
        var total: Int64
        var received: Int64
        var profileID: UUID?
        var transfer: HTTPTransfer.State?
        var resumeData: Data?
        var handedOver: Bool?
        var interrupted: Bool?
        var number: Int?
    }

    var record: Record {
        var transfer = transfer?.snapshot() ?? transferState
        // Cookies are read afresh when it goes on.
        transfer?.headers["Cookie"] = nil
        return Record(id: id, name: name, url: url, started: started, state: state, total: total, received: received, profileID: profileID,
                      transfer: transfer, resumeData: resumeData, handedOver: handedOver, interrupted: interrupted, number: number)
    }

    init(record: Record, store: WKWebsiteDataStore?) {
        id = record.id
        name = record.name
        url = record.url
        started = record.started
        state = record.state
        total = record.total
        received = record.received
        isPrivate = false
        profileID = record.profileID
        resumeData = record.resumeData
        handedOver = record.handedOver ?? false
        interrupted = record.interrupted ?? false
        number = record.number
        self.store = store
        transferState = record.transfer
        // The app's folders move when it's updated.
        transferState?.partPath = partFile.path
        transferState?.destination = file.path
        if state == .running, !handedOver {
            state = .paused
            interrupted = true
        }
    }
}
