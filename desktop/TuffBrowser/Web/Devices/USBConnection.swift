import Foundation

/// A request on a device's control endpoint.
struct USBSetup {
    enum Kind: String { case standard, `class`, vendor }
    enum Recipient: String { case device, interface, endpoint, other }

    let kind: Kind
    let recipient: Recipient
    let request: UInt8
    let value: UInt16
    let index: UInt16

    func requestType(incoming: Bool) -> UInt8 {
        let kinds: [Kind: UInt8] = [.standard: 0, .class: 0x20, .vendor: 0x40]
        let recipients: [Recipient: UInt8] = [.device: 0, .interface: 1, .endpoint: 2, .other: 3]
        return (incoming ? 0x80 : 0) | kinds[kind]! | recipients[recipient]!
    }
}

/// How a transfer went. `data` is what came in, `count` how much went either way.
struct USBOutcome {
    enum Status { case ok, stall, babble, cancelled, failed, disconnected }

    var status: Status
    var data = Data()
    var count = 0
    /// Isochronous transfers: how each packet went.
    var packets: [(status: Status, count: Int)] = []
}

/// The device itself: `USBDeviceIO`, or something playing its part in a test. Everything is called
/// on the connection's queue; `done` may come from any thread.
protocol USBHardware: AnyObject {
    /// Whether changing configurations is permitted (`USBDeviceIO.isOwner`).
    var canConfigure: Bool { get }
    func open() -> Bool
    /// The value of the configuration in use.
    func configuration() -> Int?
    func configure(_ value: Int) -> Bool
    func claim(_ interface: Int) -> Bool
    /// Ends the interface's transfers, then lets it go.
    func release(_ interface: Int)
    func select(_ interface: Int, alternate: Int) -> Bool
    func clearHalt(_ endpoint: UInt8) -> Bool
    /// `length` is how much to read; nil to send `data`.
    func control(_ setup: USBSetup, data: Data, length: Int?, done: @escaping (USBOutcome) -> Void)
    func transfer(_ endpoint: UInt8, data: Data, length: Int, done: @escaping (USBOutcome) -> Void)
    /// One packet per turn of the endpoint, each of the length given. What came in is laid out by those lengths.
    func isochronous(_ endpoint: USBEndpoint, data: Data, lengths: [Int], done: @escaping (USBOutcome) -> Void)
    /// One of the device's own texts.
    func text(_ index: UInt8) -> String?
    /// Restarts the device's side of USB. When it says yes, this object is finished with, and the
    /// device comes back as another. When it says no, nothing has changed.
    func reset() -> Bool
    /// Ends every transfer and lets everything go.
    func close()
}

/// A USB device a page has open. Decides what the page may do with it: the script's own checks are
/// in the page's reach, so they are all made again here.
final class USBConnection {
    typealias Problem = PageDevices.Problem

    /// Chrome's limit for one transfer.
    static let mostBytes = 32 << 20

    // On `queue`, from here on.
    private var hardware: USBHardware
    private let description: USBDescription
    private let queue = DispatchQueue(label: "Tuff.USB", qos: .userInitiated)
    private var active: USBConfiguration?
    /// The claimed interfaces, with the alternate setting each is on.
    private var claimed: [Int: Int] = [:]
    private var ended = false

    private let lock = NSLock()
    private var unplugged = false

    /// Opens the device off the main thread. `done` is called on the main one, with the
    /// configuration in use and the names of configurations and alternates that have one.
    static func open(
        _ hardware: USBHardware, description: USBDescription,
        done: @escaping (Result<(connection: USBConnection, active: Int?, names: [String: String], interfaceNames: [String: String]), Problem>) -> Void
    ) {
        let connection = USBConnection(hardware, description: description)
        connection.queue.async {
            guard hardware.open() else {
                DispatchQueue.main.async { done(.failure(Problem(name: "SecurityError", message: "Access denied."))) }
                return
            }
            let value = hardware.configuration()
            connection.active = description.configurations.first { $0.value == value }
            let active = connection.active == nil ? nil : value
            var names: [String: String] = [:]
            var interfaceNames: [String: String] = [:]
            var cachedText: [UInt8: String?] = [:]
            func readText(_ index: UInt8) -> String? {
                if let known = cachedText[index] { return known }
                let value = hardware.text(index)
                cachedText[index] = value
                return value
            }
            for configuration in description.configurations {
                if configuration.nameIndex != 0 {
                    names[String(configuration.value)] = readText(configuration.nameIndex)
                }
                for iface in configuration.interfaces {
                    for alt in iface.alternates where alt.name == nil && alt.nameIndex != 0 {
                        if let text = readText(alt.nameIndex) {
                            interfaceNames["\(configuration.value):\(iface.number):\(alt.setting)"] = text
                        }
                    }
                }
            }
            DispatchQueue.main.async { done(.success((connection, active, names, interfaceNames))) }
        }
    }

    private init(_ hardware: USBHardware, description: USBDescription) {
        self.hardware = hardware
        self.description = description
    }

    // MARK: Setting up

    private func change(_ reply: @escaping (Problem?) -> Void, _ work: @escaping () -> Problem?) {
        queue.async { [self] in
            let problem = ended ? .usbNotOpen : work()
            reply(problem != nil && isUnplugged ? .disconnected : problem)
        }
    }

    func configure(_ value: Int, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            guard let configuration = description.configurations.first(where: { $0.value == value }) else { return .failed("Unable to set device configuration.") }
            if active?.value == value { return nil }
            guard hardware.canConfigure else { return .failed("Unable to set device configuration.") }
            let previous = claimed
            claimed.keys.forEach(hardware.release)
            claimed = [:]
            guard hardware.configure(value) else {
                // Restore previously claimed interfaces so JS and Swift state stay aligned.
                for (number, setting) in previous {
                    guard hardware.claim(number) else { continue }
                    let first = interface(number)?.alternates.first { $0.setting == 0 }?.setting ?? 0
                    if setting == first || hardware.select(number, alternate: setting) {
                        claimed[number] = setting
                    } else {
                        claimed[number] = first
                    }
                }
                return .failed("Unable to set device configuration.")
            }
            active = configuration
            return nil
        }
    }

    func claim(_ number: Int, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            guard let interface = interface(number) else { return .failed("Unable to claim interface.") }
            guard !interface.isProtected else {
                return Problem(name: "SecurityError", message: "The requested interface implements a protected class.")
            }
            if claimed[number] != nil { return nil }
            guard hardware.claim(number) else { return .failed("Unable to claim interface.") }
            claimed[number] = interface.alternates.first { $0.setting == 0 }?.setting ?? interface.alternates.first?.setting ?? 0
            return nil
        }
    }

    func release(_ number: Int, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            if claimed.removeValue(forKey: number) != nil { hardware.release(number) }
            return nil
        }
    }

    func select(_ number: Int, alternate: Int, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            guard claimed[number] != nil, interface(number)?.alternates.contains(where: { $0.setting == alternate }) == true,
                  hardware.select(number, alternate: alternate) else { return .failed("Unable to set device interface.") }
            claimed[number] = alternate
            return nil
        }
    }

    func clearHalt(_ endpoint: UInt8, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            isAvailable(endpoint) && hardware.clearHalt(endpoint) ? nil : .failed("Unable to clear endpoint.")
        }
    }

    private func interface(_ number: Int) -> USBInterface? { active?.interfaces.first { $0.number == number } }

    /// Whether an endpoint is part of an interface the page has claimed, on the setting it is on.
    private func isAvailable(_ address: UInt8) -> Bool { endpoint(address) != nil }

    private func endpoint(_ address: UInt8) -> USBEndpoint? {
        for (number, setting) in claimed {
            let alternate = interface(number)?.alternates.first { $0.setting == setting }
            if let found = alternate?.endpoints.first(where: { $0.address == address }) { return found }
        }
        return nil
    }

    // MARK: Resetting

    func reset(reply: @escaping (Bool) -> Void) {
        queue.async { [self] in reply(!ended && hardware.reset()) }
    }

    /// Goes on with the device as it came back from a reset, set up as it was.
    func resume(on hardware: USBHardware, reply: @escaping (Problem?) -> Void) {
        change(reply) { [self] in
            func fail() -> Problem {
                hardware.close()
                ended = true
                claimed = [:]
                return .failed("Unable to reset the device.")
            }
            guard hardware.open() else { return fail() }
            self.hardware = hardware
            guard active == nil || hardware.configuration() == active?.value || hardware.configure(active?.value ?? 0) else {
                return fail()
            }
            for (number, setting) in claimed {
                let first = interface(number)?.alternates.first { $0.setting == 0 }?.setting ?? setting
                guard hardware.claim(number), setting == first || hardware.select(number, alternate: setting) else {
                    return fail()
                }
            }
            return nil
        }
    }

    // MARK: Transfers

    /// `length` is how much to read; nil to send `data`.
    func control(_ setup: USBSetup, data: Data, length: Int?, reply: @escaping (USBOutcome?, Problem?) -> Void) {
        queue.async { [self] in
            guard !ended else { return reply(nil, isUnplugged ? .disconnected : .usbNotOpen) }
            guard allows(setup, incoming: length != nil), data.count <= 0xFFFF, (0...0xFFFF).contains(length ?? 0) else { return reply(nil, .notAllowed) }
            hardware.control(setup, data: data, length: length) { self.settle($0, reply) }
        }
    }

    private func allows(_ setup: USBSetup, incoming: Bool) -> Bool {
        switch setup.recipient {
        case .interface:
            guard claimed[Int(setup.index & 0xFF)] != nil else { return false }
            // Alternate settings must go through `selectAlternateInterface` so macOS pipes stay in sync.
            if setup.kind == .standard, !incoming, setup.request == 11 { return false }
        case .endpoint:
            guard isAvailable(UInt8(setup.index & 0x8F)) else { return false }
            // Halt clearing/setting on an endpoint must go through `clearHalt`.
            if setup.kind == .standard, !incoming, [1, 3].contains(setup.request), setup.value == 0 { return false }
        // The device's address and configuration are macOS's to change (`configure` asks it to).
        case .device: if setup.kind == .standard, !incoming, [5, 9].contains(setup.request) { return false }
        case .other: break
        }
        return true
    }

    func transfer(_ endpoint: UInt8, data: Data, length: Int, reply: @escaping (USBOutcome?, Problem?) -> Void) {
        queue.async { [self] in
            guard !ended else { return reply(nil, isUnplugged ? .disconnected : .usbNotOpen) }
            guard let found = self.endpoint(endpoint), found.kind != .isochronous, data.count <= Self.mostBytes, (0...Self.mostBytes).contains(length) else {
                return reply(nil, .notAllowed)
            }
            hardware.transfer(endpoint, data: data, length: length) { self.settle($0, reply) }
        }
    }

    /// `lengths` are the packets'; `data` is all of them on end, going out.
    func isochronous(_ endpoint: UInt8, data: Data, lengths: [Int], reply: @escaping (USBOutcome?, Problem?) -> Void) {
        queue.async { [self] in
            guard !ended else { return reply(nil, isUnplugged ? .disconnected : .usbNotOpen) }
            let total = lengths.reduce(0) { $0 &+ $1 }
            guard let found = self.endpoint(endpoint), found.kind == .isochronous, !lengths.isEmpty, lengths.count <= 1 << 16,
                  lengths.allSatisfy({ (0...0xFFFF).contains($0) }), total <= Self.mostBytes,
                  endpoint & 0x80 != 0 || data.count == total else { return reply(nil, .notAllowed) }
            hardware.isochronous(found, data: data, lengths: lengths) { outcome in
                // One packet that failed for good ends the lot, as in Chrome.
                let bad = outcome.packets.first { ![.ok, .stall, .babble].contains($0.status) }?.status
                var outcome = outcome
                if outcome.status == .ok, let bad { outcome.status = bad }
                self.settle(outcome, reply)
            }
        }
    }

    private func settle(_ outcome: USBOutcome, _ reply: (USBOutcome?, Problem?) -> Void) {
        switch outcome.status {
        case .ok, .stall, .babble: reply(outcome, nil)
        case _ where isUnplugged: reply(nil, .disconnected)
        case .disconnected: reply(nil, .disconnected)
        case .cancelled: reply(nil, Problem(name: "AbortError", message: "The transfer was cancelled."))
        case .failed: reply(nil, .failed("A transfer error has occurred."))
        }
    }

    // MARK: Ending

    private var isUnplugged: Bool { lock.withLock { unplugged } }

    /// Unplugged, or taken back by the user.
    func deviceGone() {
        lock.withLock { unplugged = true }
        close {}
    }

    func close(done: @escaping () -> Void) {
        queue.async { [self] in
            if !ended {
                ended = true
                claimed = [:]
                hardware.close()
            }
            done()
        }
    }
}

extension PageDevices.Problem {
    static let disconnected = PageDevices.Problem(name: "NotFoundError", message: "The device was disconnected.")
    static let usbNotOpen = PageDevices.Problem(name: "InvalidStateError", message: "The device must be opened first.")
    static let notAllowed = PageDevices.Problem(name: "SecurityError", message: "The transfer was not allowed.")
    static func failed(_ message: String) -> PageDevices.Problem { PageDevices.Problem(name: "NetworkError", message: message) }
}
