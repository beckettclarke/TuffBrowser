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
}

/// The device itself: `USBDeviceIO`, or something playing its part in a test. Everything is called
/// on the connection's queue; `done` may come from any thread.
protocol USBHardware: AnyObject {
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
    /// Ends every transfer and lets everything go.
    func close()
}

/// A USB device a page has open. Decides what the page may do with it: the script's own checks are
/// in the page's reach, so they are all made again here.
final class USBConnection {
    typealias Problem = PageDevices.Problem

    /// Chrome's limit for one transfer.
    static let mostBytes = 32 << 20

    private let hardware: USBHardware
    private let description: USBDescription
    private let queue = DispatchQueue(label: "Tuff.USB", qos: .userInitiated)
    // On `queue`.
    private var active: USBConfiguration?
    /// The claimed interfaces, with the alternate setting each is on.
    private var claimed: [Int: Int] = [:]
    private var ended = false

    private let lock = NSLock()
    private var unplugged = false

    /// Opens the device off the main thread. `done` is called on the main one, with the
    /// configuration in use.
    static func open(
        _ hardware: USBHardware, description: USBDescription, done: @escaping (Result<(connection: USBConnection, active: Int?), Problem>) -> Void
    ) {
        let connection = USBConnection(hardware, description: description)
        connection.queue.async {
            guard hardware.open() else {
                DispatchQueue.main.async { done(.failure(Problem(name: "SecurityError", message: "Access denied."))) }
                return
            }
            let value = hardware.configuration()
            connection.active = description.configurations.first { $0.value == value }
            DispatchQueue.main.async { done(.success((connection, connection.active == nil ? nil : value))) }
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
            claimed.keys.forEach(hardware.release)
            claimed = [:]
            guard hardware.configure(value) else { return .failed("Unable to set device configuration.") }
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
    private func isAvailable(_ address: UInt8) -> Bool {
        claimed.contains { number, setting in
            interface(number)?.alternates.first { $0.setting == setting }?.endpoints.contains { $0.address == address && $0.kind != .isochronous } ?? false
        }
    }

    // MARK: Transfers

    /// `length` is how much to read; nil to send `data`.
    func control(_ setup: USBSetup, data: Data, length: Int?, reply: @escaping (USBOutcome?, Problem?) -> Void) {
        queue.async { [self] in
            guard !ended else { return reply(nil, isUnplugged ? .disconnected : .usbNotOpen) }
            guard allows(setup, incoming: length != nil), data.count <= 0xFFFF, length ?? 0 <= 0xFFFF else { return reply(nil, .notAllowed) }
            hardware.control(setup, data: data, length: length) { self.settle($0, reply) }
        }
    }

    private func allows(_ setup: USBSetup, incoming: Bool) -> Bool {
        switch setup.recipient {
        case .interface: guard claimed[Int(setup.index & 0xFF)] != nil else { return false }
        case .endpoint: guard isAvailable(UInt8(setup.index & 0x8F)) else { return false }
        // The device's address and configuration are macOS's to change (`configure` asks it to).
        case .device: if setup.kind == .standard, !incoming, [5, 9].contains(setup.request) { return false }
        case .other: break
        }
        return true
    }

    func transfer(_ endpoint: UInt8, data: Data, length: Int, reply: @escaping (USBOutcome?, Problem?) -> Void) {
        queue.async { [self] in
            guard !ended else { return reply(nil, isUnplugged ? .disconnected : .usbNotOpen) }
            guard isAvailable(endpoint), data.count <= Self.mostBytes, (0...Self.mostBytes).contains(length) else { return reply(nil, .notAllowed) }
            hardware.transfer(endpoint, data: data, length: length) { self.settle($0, reply) }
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
