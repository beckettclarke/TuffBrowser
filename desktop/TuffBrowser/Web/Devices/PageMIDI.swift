import CryptoKit
import Foundation

/// One page's use of Web MIDI: what `PageMIDIScript` asks, answered. The site has the user's permission by then
/// (`SitePermissionKind.midi`), which as in Chrome covers playing instruments and changing what is stored in them.
@MainActor
final class PageMIDI {
    private static var pages = NSHashTable<PageMIDI>.weakObjects()

    let site: DevicePermissions.Site
    private var inputs: Set<Int32> = []
    /// Whether it asked for system exclusive messages.
    private var exclusive = false
    private(set) var isStarted = false
    private var watching: PageDevices.Reply?
    private var events: [[Any]] = []

    init(site: DevicePermissions.Site) { self.site = site }

    private static func prepare() {
        let hub = MIDIHub.shared
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_MIDI_TEST"] != nil, testing == nil {
            let synth = PretendSynth()
            testing = synth
            hub.endpoints = { ([synth.input], [synth.output]) }
        }
        #endif
        hub.onMessage = { port, message, at in
            for page in pages.allObjects where page.inputs.contains(port) && (page.exclusive || message.first != 0xF0) {
                page.tell(["message", page.name(port), Data(message).base64EncodedString(), at])
            }
        }
        hub.onChange = { port, connected in
            for page in pages.allObjects { page.tell(["port", page.describe(port), connected]) }
        }
    }

    #if DEBUG
    private static var testing: PretendSynth?
    #endif

    // MARK: What the page asks

    func start(_ body: [String: Any], reply: @escaping PageDevices.Reply) {
        Self.prepare()
        if body["sysex"] as? Bool == true { exclusive = true }
        MIDIHub.shared.start { [weak self] worked in
            guard let self, worked else { return reply(nil, .init(name: "InvalidStateError", message: "Platform dependent initialization failed.")) }
            isStarted = true
            Self.pages.add(self)
            reply(MIDIHub.shared.ports.map(describe), nil)
        }
    }

    func perform(_ what: String, _ body: [String: Any], reply: @escaping PageDevices.Reply) {
        // The page's clock against Tuff's, for the times of messages.
        if what == "clock" { return reply(MIDIHub.now, nil) }
        guard isStarted else { return reply(nil, .badRequest) }
        if what == "watch" {
            watching?([Any](), nil)
            watching = reply
            return flush()
        }
        let hub = MIDIHub.shared
        // A port that has gone: nothing to do, and no mistake of the page's.
        guard let port = hub.ports.first(where: { name($0.id) == body["id"] as? String }) else {
            if what == "close", let id = inputs.first(where: { name($0) == body["id"] as? String }) { release(id) }
            return reply(nil, nil)
        }
        switch what {
        case "open": if port.isInput, inputs.insert(port.id).inserted { hub.openInput(port.id) }
        case "close": release(port.id)
        case "send":
            guard !port.isInput, let data = (body["data"] as? String).flatMap({ Data(base64Encoded: $0) }), MIDIStream.isWhole(data),
                  exclusive || !data.contains(0xF0) else { return reply(nil, .badRequest) }
            hub.send(data, to: port.id, at: body["at"] as? Double)
        default: return reply(nil, .badRequest)
        }
        reply(nil, nil)
    }

    private func release(_ port: Int32) {
        if inputs.remove(port) != nil { MIDIHub.shared.closeInput(port) }
    }

    private func describe(_ port: MIDIPortInfo) -> [String: Any] {
        ["id": name(port.id), "type": port.isInput ? "input" : "output", "name": port.name, "manufacturer": port.manufacturer, "version": port.version]
    }

    /// Pages keep a port's ID to find it again next time. Each site and profile gets its own, or they could compare them.
    private func name(_ port: Int32) -> String {
        if let known = names[port] { return known }
        let text = [site.origin, site.profileID?.uuidString ?? "", site.incognito ? Self.passing : "", String(port)].joined(separator: "|")
        let name = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02X", $0) }.joined()
        names[port] = name
        return name
    }

    private var names: [Int32: String] = [:]
    private static let passing = UUID().uuidString

    // MARK: What it hears

    private func tell(_ event: [Any]) {
        events.append(event)
        // A page that has stopped listening, or can't keep up, loses the oldest.
        if events.count > 10_000 { events.removeFirst(events.count - 10_000) }
        flush()
    }

    private func flush() {
        guard !events.isEmpty, let reply = watching else { return }
        let told = events
        (events, watching) = ([], nil)
        reply(told, nil)
    }

    /// The page was left, or the site may not any more.
    func end() {
        inputs.forEach { MIDIHub.shared.closeInput($0) }
        Self.pages.remove(self)
        (inputs, events, isStarted) = ([], [], false)
        watching?(nil, .lost)
        watching = nil
    }

    /// The user took a site's permission back.
    static func stop(origin: String, profileID: UUID?, incognito: Bool) {
        for page in pages.allObjects where page.site.origin == origin && page.site.incognito == incognito
            && (incognito || profileID == nil || page.site.profileID == profileID) { page.end() }
    }
}
