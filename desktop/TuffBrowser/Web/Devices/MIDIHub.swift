import CoreMIDI
import Foundation

/// A keyboard, a synthesiser, or an app that acts as one, as pages see it.
struct MIDIPortInfo: Equatable {
    let id: Int32
    let isInput: Bool
    let name: String
    let manufacturer: String
    let version: String
}

/// Cuts what a MIDI device sends into whole messages: CoreMIDI may hand over several at once, or a long one in pieces.
struct MIDIStream {
    private var message: [UInt8] = []
    private var needed = 0
    /// The last channel message's, which the ones after it may leave out.
    private var running: UInt8?

    /// The message this byte ends, if it does.
    mutating func add(_ byte: UInt8) -> [UInt8]? {
        switch byte {
        case 0xF9, 0xFD: return nil
        // Clock and the like may come in the middle of anything.
        case 0xF8...: return [byte]
        case 0xF7:
            defer { drop() }
            return message.first == 0xF0 ? message + [byte] : nil
        case 0x80...:
            drop()
            running = byte < 0xF0 ? byte : nil
            guard let length = Self.length(byte) else { return nil }
            message = [byte]
            needed = length
        default:
            if message.isEmpty {
                guard let running, let length = Self.length(running) else { return nil }
                message = [running]
                needed = length
            }
            // No instrument sends one this long; it would only fill the memory.
            guard message.count < 1 << 24 else { drop(); return nil }
            message.append(byte)
        }
        guard message.count == needed else { return nil }
        defer { drop() }
        return message
    }

    private mutating func drop() { (message, needed) = ([], 0) }

    /// With its status byte. System exclusive messages go on until their end; nil for those that aren't used.
    private static func length(_ status: UInt8) -> Int? {
        switch status {
        case 0xF0: .max
        case 0xF1, 0xF3: 2
        case 0xF2: 3
        case 0xF6: 1
        case 0xF0...: nil
        case 0xC0..<0xE0: 2
        default: 3
        }
    }

    /// Whether these are whole messages, each with its status byte, and nothing else: what a page may send.
    static func isWhole(_ data: Data) -> Bool {
        var stream = MIDIStream(), count = 0
        for byte in data {
            stream.running = nil
            count += stream.add(byte)?.count ?? 0
        }
        return count == data.count
    }
}

/// CoreMIDI, for the pages using Web MIDI. Its calls can wait on macOS's MIDI server, so they are made on `queue`;
/// everything here is called, and answers, on the main thread.
@MainActor
final class MIDIHub {
    static let shared = MIDIHub()

    /// What is there. The tests give it their own, so they never touch a developer's instruments.
    var endpoints: @Sendable () -> (inputs: [MIDIEndpointRef], outputs: [MIDIEndpointRef]) = {
        ((0..<MIDIGetNumberOfSources()).map(MIDIGetSource), (0..<MIDIGetNumberOfDestinations()).map(MIDIGetDestination))
    }

    private(set) var ports: [MIDIPortInfo] = []
    /// `at` is in milliseconds since the Mac started.
    var onMessage: ((_ port: Int32, _ message: [UInt8], _ at: Double) -> Void)?
    var onChange: ((_ port: MIDIPortInfo, _ connected: Bool) -> Void)?

    private let queue = DispatchQueue(label: "tuff.midi", qos: .userInteractive)
    private let machine = Machine()
    private var isStarted = false
    private var starting: [(Bool) -> Void] = []
    /// How many use each input.
    private var open: [Int32: Int] = [:]
    private var streams: [Int32: MIDIStream] = [:]

    /// CoreMIDI's side, used on `queue` only.
    private final class Machine: @unchecked Sendable {
        var client = MIDIClientRef(), input = MIDIPortRef(), output = MIDIPortRef()
        var known: [Int32: MIDIEndpointRef] = [:]
        var connected: Set<Int32> = []
    }

    /// Milliseconds since the Mac started, as CoreMIDI and pages' `performance.now()` count them.
    nonisolated static var now: Double { milliseconds(mach_absolute_time()) }
    private nonisolated static let rate: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1_000_000
    }()
    private nonisolated static func milliseconds(_ time: UInt64) -> Double { Double(time) * rate }
    private nonisolated static func hostTime(_ milliseconds: Double) -> UInt64 { UInt64(max(milliseconds, 0) / rate) }

    /// False when macOS's MIDI doesn't work.
    func start(done: @escaping (Bool) -> Void) {
        if isStarted { return done(true) }
        starting.append(done)
        guard starting.count == 1 else { return }
        let finish: @MainActor @Sendable (Bool, [MIDIPortInfo]) -> Void = { [weak self] worked, found in
            guard let self else { return }
            (isStarted, ports) = (worked, found)
            let waiting = starting
            starting = []
            waiting.forEach { $0(worked) }
        }
        queue.async { [machine, endpoints] in
            let changed: MIDINotifyBlock = { message in
                guard message.pointee.messageID == .msgSetupChanged else { return }
                DispatchQueue.main.async { MIDIHub.shared.refresh() }
            }
            let heard: MIDIReadBlock = { list, source in
                let port = Int32(truncatingIfNeeded: Int(bitPattern: source))
                var pieces: [(Data, UInt64)] = []
                for packet in list.unsafeSequence() {
                    let length = Int(packet.pointee.length), offset = MemoryLayout<MIDIPacket>.offset(of: \.data)!
                    pieces.append((Data(bytes: UnsafeRawPointer(packet) + offset, count: length), packet.pointee.timeStamp))
                }
                DispatchQueue.main.async { [pieces] in MIDIHub.shared.received(pieces, from: port) }
            }
            let worked = MIDIClientCreateWithBlock("Tuff" as CFString, &machine.client, changed) == noErr
                && MIDIInputPortCreateWithBlock(machine.client, "Tuff in" as CFString, &machine.input, heard) == noErr
                && MIDIOutputPortCreate(machine.client, "Tuff out" as CFString, &machine.output) == noErr
            let found = worked ? Self.look(endpoints(), machine) : []
            DispatchQueue.main.async { finish(worked, found) }
        }
    }

    private nonisolated static func look(_ endpoints: (inputs: [MIDIEndpointRef], outputs: [MIDIEndpointRef]), _ machine: Machine) -> [MIDIPortInfo] {
        var known: [Int32: MIDIEndpointRef] = [:]
        func describe(_ endpoint: MIDIEndpointRef, isInput: Bool) -> MIDIPortInfo? {
            func number(_ property: CFString) -> Int32? {
                var value: Int32 = 0
                return MIDIObjectGetIntegerProperty(endpoint, property, &value) == noErr ? value : nil
            }
            func text(_ property: CFString) -> String {
                var value: Unmanaged<CFString>?
                return MIDIObjectGetStringProperty(endpoint, property, &value) == noErr ? value?.takeRetainedValue() as String? ?? "" : ""
            }
            // Without an ID it is on its way out; offline, it was here once.
            guard let id = number(kMIDIPropertyUniqueID), id != 0, number(kMIDIPropertyOffline) != 1 else { return nil }
            known[id] = endpoint
            return MIDIPortInfo(
                id: id, isInput: isInput, name: text(kMIDIPropertyDisplayName), manufacturer: text(kMIDIPropertyManufacturer),
                version: number(kMIDIPropertyDriverVersion).map(String.init) ?? ""
            )
        }
        let found = endpoints.inputs.compactMap { describe($0, isInput: true) } + endpoints.outputs.compactMap { describe($0, isInput: false) }
        machine.known = known
        machine.connected.formIntersection(known.keys)
        return found
    }

    func refresh() {
        guard isStarted else { return }
        queue.async { [machine, endpoints] in
            let found = Self.look(endpoints(), machine)
            DispatchQueue.main.async { MIDIHub.shared.update(found) }
        }
    }

    private func update(_ found: [MIDIPortInfo]) {
        let before = ports
        ports = found
        for port in before where !found.contains(where: { $0.id == port.id }) {
            streams[port.id] = nil
            onChange?(port, false)
        }
        for port in found where !before.contains(where: { $0.id == port.id }) {
            onChange?(port, true)
            if open[port.id] != nil { connect(port.id) }
        }
    }

    // MARK: Messages

    /// Starts listening to an input. Each call is undone by a `closeInput`.
    func openInput(_ id: Int32) {
        open[id, default: 0] += 1
        if open[id] == 1 { connect(id) }
    }

    func closeInput(_ id: Int32) {
        guard let count = open[id] else { return }
        open[id] = count > 1 ? count - 1 : nil
        guard count == 1 else { return }
        streams[id] = nil
        queue.async { [machine] in
            guard machine.connected.remove(id) != nil, let endpoint = machine.known[id] else { return }
            MIDIPortDisconnectSource(machine.input, endpoint)
        }
    }

    private func connect(_ id: Int32) {
        queue.async { [machine] in
            guard let endpoint = machine.known[id], machine.connected.insert(id).inserted else { return }
            MIDIPortConnectSource(machine.input, endpoint, UnsafeMutableRawPointer(bitPattern: Int(id)))
        }
    }

    private func received(_ pieces: [(Data, UInt64)], from port: Int32) {
        guard open[port] != nil else { return }
        for (data, time) in pieces {
            for byte in data {
                if let message = streams[port, default: MIDIStream()].add(byte) { onMessage?(port, message, time == 0 ? Self.now : Self.milliseconds(time)) }
            }
        }
    }

    /// `at` nil: now. CoreMIDI keeps later ones until their time.
    func send(_ data: Data, to id: Int32, at: Double?) {
        queue.async { [machine] in
            guard let endpoint = machine.known[id] else { return }
            // A packet's length is 16 bits; a longer message goes in several.
            var rest = data[...]
            let time = at.map(Self.hostTime) ?? 0
            while !rest.isEmpty {
                let piece = [UInt8](rest.prefix(1 << 15)), room = piece.count + 64
                rest = rest.dropFirst(piece.count)
                let list = UnsafeMutableRawPointer.allocate(byteCount: room, alignment: MemoryLayout<MIDIPacketList>.alignment)
                defer { list.deallocate() }
                let packets = list.bindMemory(to: MIDIPacketList.self, capacity: 1)
                _ = MIDIPacketListAdd(packets, room, MIDIPacketListInit(packets), time, piece.count, piece)
                MIDISend(machine.output, endpoint, packets)
            }
        }
    }
}

#if DEBUG
/// An instrument that isn't there, which sends back what it is sent, for tests and `TUFF_MIDI_TEST=1`.
final class PretendSynth: @unchecked Sendable {
    let input: MIDIEndpointRef, output: MIDIEndpointRef
    private let client: MIDIClientRef

    init(name: String = "Pretend Synth") {
        var client = MIDIClientRef(), source = MIDIEndpointRef(), destination = MIDIEndpointRef()
        MIDIClientCreateWithBlock("Tuff test" as CFString, &client, nil)
        MIDISourceCreate(client, name as CFString, &source)
        let echo = source
        MIDIDestinationCreateWithBlock(client, name as CFString, &destination) { list, _ in MIDIReceived(echo, list) }
        for endpoint in [source, destination] { MIDIObjectSetStringProperty(endpoint, kMIDIPropertyManufacturer, "Tuff" as CFString) }
        (self.client, input, output) = (client, source, destination)
    }

    func play(_ bytes: [UInt8]) {
        var packets = MIDIPacketList()
        _ = MIDIPacketListAdd(&packets, MemoryLayout<MIDIPacketList>.size, MIDIPacketListInit(&packets), mach_absolute_time(), bytes.count, bytes)
        MIDIReceived(input, &packets)
    }

    func remove() { MIDIClientDispose(client) }
}
#endif
