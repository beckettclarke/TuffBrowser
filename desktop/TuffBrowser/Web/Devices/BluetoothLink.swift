import CoreBluetooth

/// Bluetooth Low Energy devices, as Web Bluetooth needs them: `BluetoothRadio` finds them, a `BluetoothLink` is the
/// connection to one, shared by the pages using it. `CoreRadio` is the Mac's own radio; `PretendRadio` stands in for
/// it in tests.

typealias DeviceProblem = PageDevices.Problem

extension DeviceProblem {
    static let bluetoothOutOfRange = Self(name: "NetworkError", message: "Bluetooth Device is no longer in range.")
    static let bluetoothConnectFailed = Self(name: "NetworkError", message: "Connection failed for unknown reason.")
    static let bluetoothPairingFailed = Self(name: "NetworkError", message: "Authentication failed.")
    static let bluetoothBusy = Self(name: "NetworkError", message: "GATT operation already in progress.")
    static let bluetoothNotPaired = Self(name: "NetworkError", message: "GATT Error: Not paired.")
    static let bluetoothNotSupported = Self(name: "NotSupportedError", message: "GATT Error: Not supported.")
    static let bluetoothNotPermitted = Self(name: "NotSupportedError", message: "GATT operation not permitted.")
    static let bluetoothFailed = Self(name: "NotSupportedError", message: "GATT operation failed for unknown reason.")
    static let bluetoothNotAuthorized = Self(name: "SecurityError", message: "GATT operation not authorized.")
    static let bluetoothBadLength = Self(name: "InvalidModificationError", message: "GATT Error: invalid attribute length.")
}

/// Something heard while looking for devices.
struct BluetoothSighting {
    let id: UUID
    /// What it calls itself, in its advertisement and once connected.
    var names: [String] = []
    var services: Set<String> = []
    var manufacturerData: [Int: Data] = [:]
    var isConnected = false

    /// Advertisements come in parts.
    mutating func add(_ other: BluetoothSighting) {
        for name in other.names where !names.contains(name) { names.append(name) }
        services.formUnion(other.services)
        manufacturerData.merge(other.manufacturerData) { $1 }
        isConnected = isConnected || other.isConnected
    }
}

/// UUIDs as pages write them: whole and in lower case.
enum BluetoothID {
    static func full(_ short: String) -> String {
        switch short.count {
        case 4: "0000\(short.lowercased())-0000-1000-8000-00805f9b34fb"
        case 8: "\(short.lowercased())-0000-1000-8000-00805f9b34fb"
        default: short.lowercased()
        }
    }

    static func full(_ id: CBUUID) -> String { full(id.uuidString) }
}

// What a connected device has. Compared by identity: a device may have two of the same UUID.

final class GATTService {
    let uuid: String
    let characteristics: [GATTCharacteristic]
    init(_ uuid: String, _ characteristics: [GATTCharacteristic]) { (self.uuid, self.characteristics) = (uuid, characteristics) }
}

final class GATTCharacteristic {
    let uuid: String
    let properties: CBCharacteristicProperties
    let descriptors: [GATTDescriptor]
    /// The `CBCharacteristic`.
    let native: CBCharacteristic?
    init(_ uuid: String, _ properties: CBCharacteristicProperties, _ descriptors: [GATTDescriptor] = [], native: CBCharacteristic? = nil) {
        (self.uuid, self.properties, self.descriptors, self.native) = (uuid, properties, descriptors, native)
    }
}

final class GATTDescriptor {
    let uuid: String
    let native: CBDescriptor?
    init(_ uuid: String, native: CBDescriptor? = nil) { (self.uuid, self.native) = (uuid, native) }
}

@MainActor
protocol BluetoothRadio: AnyObject {
    var state: BluetoothRadioState { get }
    /// Told when `state` changes.
    var onState: (() -> Void)? { get set }
    /// Turns to the Mac's Bluetooth, which macOS asks the user about the first time.
    func start()
    /// Reports what is nearby until `stopScan`, and at once the devices already connected to this Mac that have
    /// one of `services`: those don't advertise.
    func scan(for services: Set<String>, heard: @escaping (BluetoothSighting) -> Void)
    func stopScan()
    /// The way to a device heard earlier.
    func link(to id: UUID) -> BluetoothLink?
}

enum BluetoothRadioState { case starting, on, off, denied, unsupported }

/// The other end of a connection. Every `done` is called exactly once, a disconnection included.
@MainActor
protocol BluetoothHardware: AnyObject {
    var onDisconnect: (() -> Void)? { get set }
    var onServicesChanged: (() -> Void)? { get set }
    var onNotify: ((GATTCharacteristic, Data) -> Void)? { get set }
    func connect(done: @escaping (DeviceProblem?) -> Void)
    func disconnect()
    func discover(done: @escaping ([GATTService]?) -> Void)
    func read(_ characteristic: GATTCharacteristic, done: @escaping (Result<Data, DeviceProblem>) -> Void)
    func write(_ data: Data, to characteristic: GATTCharacteristic, response: Bool, done: @escaping (DeviceProblem?) -> Void)
    func setNotifying(_ on: Bool, _ characteristic: GATTCharacteristic, done: @escaping (DeviceProblem?) -> Void)
    func read(_ descriptor: GATTDescriptor, done: @escaping (Result<Data, DeviceProblem>) -> Void)
    func write(_ data: Data, to descriptor: GATTDescriptor, done: @escaping (DeviceProblem?) -> Void)
}

/// A page using a link.
@MainActor
protocol BluetoothLinkUser: AnyObject {
    func linkEnded(_ link: BluetoothLink)
    func link(_ link: BluetoothLink, notified characteristic: GATTCharacteristic, _ data: Data)
}

/// The connection to one device. It is up while any page uses it.
@MainActor
final class BluetoothLink {
    let id: UUID
    private let hardware: BluetoothHardware
    private(set) var isConnected = false
    private var users: [ObjectIdentifier: BluetoothLinkUser] = [:]
    private var connecting: [ObjectIdentifier: (user: BluetoothLinkUser, done: (DeviceProblem?) -> Void)] = [:]
    private var services: [GATTService]?
    private var awaitingServices: [([GATTService]?) -> Void] = []
    private var isDiscovering = false
    /// Characteristics and descriptors with a read or write going on: one at a time each, as in Chrome.
    private var busy: Set<ObjectIdentifier> = []
    /// Who listens to which characteristic, and the switching on or off going on.
    private var listeners: [ObjectIdentifier: Set<ObjectIdentifier>] = [:]
    private var switching: [ObjectIdentifier: [() -> Void]] = [:]

    init(id: UUID, hardware: BluetoothHardware) {
        (self.id, self.hardware) = (id, hardware)
        hardware.onDisconnect = { [weak self] in self?.ended() }
        hardware.onServicesChanged = { [weak self] in self?.servicesChanged() }
        hardware.onNotify = { [weak self] in self?.notified($0, $1) }
    }

    // MARK: Connecting

    /// macOS never gives up on its own: `disconnect` calls it off, and then `done` is not called.
    func connect(_ user: BluetoothLinkUser, done: @escaping (DeviceProblem?) -> Void) {
        let key = ObjectIdentifier(user)
        if isConnected {
            users[key] = user
            return done(nil)
        }
        let first = connecting.isEmpty
        let earlier = connecting[key]?.done
        connecting[key] = (user, { earlier?($0); done($0) })
        guard first else { return }
        hardware.connect { [weak self] problem in
            guard let self else { return }
            let waiting = connecting.values
            connecting = [:]
            if problem == nil {
                // Everyone called it off meanwhile.
                guard !waiting.isEmpty else { return hardware.disconnect() }
                isConnected = true
                for one in waiting { users[ObjectIdentifier(one.user)] = one.user }
            }
            for one in waiting { one.done(problem) }
        }
    }

    func disconnect(_ user: BluetoothLinkUser) {
        let key = ObjectIdentifier(user), wasWaiting = connecting.removeValue(forKey: key) != nil
        let wasUsing = users.removeValue(forKey: key) != nil
        guard wasWaiting || wasUsing else { return }
        if users.isEmpty, connecting.isEmpty {
            if isConnected { ended() }
            hardware.disconnect()
            return
        }
        for characteristic in services?.flatMap(\.characteristics) ?? [] where listeners[ObjectIdentifier(characteristic)]?.contains(key) == true {
            stopListening(user, to: characteristic) {}
        }
    }

    private func ended() {
        let told = users.values.map { $0 }, waiting = awaitingServices, queued = switching.values.flatMap { $0.dropFirst() }
        isConnected = false
        isDiscovering = false
        (users, services, awaitingServices, busy, listeners, switching) = ([:], nil, [], [], [:], [:])
        waiting.forEach { $0(nil) }
        // They find the connection gone and say so.
        queued.forEach { $0() }
        told.forEach { $0.linkEnded(self) }
    }

    // MARK: What it has

    /// Everything the device has; nil if the connection ended first.
    func discover(done: @escaping ([GATTService]?) -> Void) {
        guard isConnected else { return done(nil) }
        if let services { return done(services) }
        awaitingServices.append(done)
        guard !isDiscovering else { return }
        isDiscovering = true
        hardware.discover { [weak self] found in
            guard let self, isDiscovering else { return }
            isDiscovering = false
            services = found
            let waiting = awaitingServices
            awaitingServices = []
            waiting.forEach { $0(found) }
        }
    }

    /// The device has other services now; the next question looks again. What pages hold of the old ones fails when used.
    private func servicesChanged() {
        services = nil
    }

    // MARK: Values

    func read(_ characteristic: GATTCharacteristic, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        guard characteristic.properties.contains(.read) else { return done(.failure(.bluetoothNotSupported)) }
        exclusively(characteristic, else: { done(.failure($0)) }) { hardware.read(characteristic, done: $0.then(done)) }
    }

    /// `response` nil: whichever the device takes, an answered write first.
    func write(_ data: Data, to characteristic: GATTCharacteristic, response: Bool?, done: @escaping (DeviceProblem?) -> Void) {
        let answered = characteristic.properties.contains(.write), unanswered = characteristic.properties.contains(.writeWithoutResponse)
        guard answered || unanswered else { return done(.bluetoothNotSupported) }
        exclusively(characteristic, else: done) { hardware.write(data, to: characteristic, response: response ?? answered, done: $0.then(done)) }
    }

    func read(_ descriptor: GATTDescriptor, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        exclusively(descriptor, else: { done(.failure($0)) }) { hardware.read(descriptor, done: $0.then(done)) }
    }

    func write(_ data: Data, to descriptor: GATTDescriptor, done: @escaping (DeviceProblem?) -> Void) {
        exclusively(descriptor, else: done) { hardware.write(data, to: descriptor, done: $0.then(done)) }
    }

    private struct Turn {
        let end: () -> Void
        func then<T>(_ done: @escaping (T) -> Void) -> (T) -> Void { { end(); done($0) } }
    }

    private func exclusively(_ attribute: AnyObject, else refuse: (DeviceProblem) -> Void, _ start: (Turn) -> Void) {
        let key = ObjectIdentifier(attribute)
        guard isConnected else { return refuse(.bluetoothOutOfRange) }
        guard busy.insert(key).inserted else { return refuse(.bluetoothBusy) }
        start(Turn { [weak self] in self?.busy.remove(key) })
    }

    // MARK: Listening

    func startListening(_ user: BluetoothLinkUser, to characteristic: GATTCharacteristic, done: @escaping (DeviceProblem?) -> Void) {
        let key = ObjectIdentifier(characteristic), listener = ObjectIdentifier(user)
        guard isConnected else { return done(.bluetoothOutOfRange) }
        guard !characteristic.properties.isDisjoint(with: [.notify, .indicate]) else { return done(.bluetoothNotSupported) }
        inTurn(key) { [weak self] next in
            guard let self else { return }
            if listeners[key]?.isEmpty == false {
                listeners[key]?.insert(listener)
                next()
                return done(nil)
            }
            hardware.setNotifying(true, characteristic) { problem in
                if problem == nil, self.users[listener] != nil { self.listeners[key, default: []].insert(listener) }
                next()
                done(problem)
            }
        }
    }

    func stopListening(_ user: BluetoothLinkUser, to characteristic: GATTCharacteristic, done: @escaping () -> Void) {
        let key = ObjectIdentifier(characteristic), listener = ObjectIdentifier(user)
        guard isConnected else { return done() }
        inTurn(key) { [weak self] next in
            guard let self, listeners[key]?.remove(listener) != nil, listeners[key]?.isEmpty == true else {
                next()
                return done()
            }
            hardware.setNotifying(false, characteristic) { _ in
                next()
                done()
            }
        }
    }

    /// Switching a characteristic on and off, one step after the other.
    private func inTurn(_ key: ObjectIdentifier, _ step: @escaping (_ next: @escaping () -> Void) -> Void) {
        let run = { [weak self] in
            step {
                guard let self, var queue = self.switching[key], !queue.isEmpty else { return }
                queue.removeFirst()
                self.switching[key] = queue.isEmpty ? nil : queue
                queue.first?()
            }
        }
        switching[key, default: []].append(run)
        if switching[key]?.count == 1 { run() }
    }

    private func notified(_ characteristic: GATTCharacteristic, _ data: Data) {
        for listener in listeners[ObjectIdentifier(characteristic)] ?? [] { users[listener]?.link(self, notified: characteristic, data) }
    }
}
