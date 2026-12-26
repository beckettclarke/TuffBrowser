#if DEBUG
import CoreBluetooth

/// Bluetooth without the hardware, for tests and `TUFF_BLUETOOTH_TEST=1`: a heart rate strap that can also be written to, which
/// echoes, and a nameless beacon.
@MainActor
final class PretendRadio: BluetoothRadio {
    var state = BluetoothRadioState.on { didSet { onState?() } }
    var onState: (() -> Void)?
    let strap = PretendStrap()
    private lazy var strapLink = BluetoothLink(id: PretendStrap.id, hardware: strap)

    func start() {}

    func scan(for services: Set<String>, heard: @escaping (BluetoothSighting) -> Void) {
        guard state == .on else { return }
        heard(BluetoothSighting(id: UUID(), manufacturerData: [0x4C: Data([2, 21, 1])]))
        heard(BluetoothSighting(id: PretendStrap.id, services: [BluetoothID.full("180d")]))
        // In two parts, as real ones do.
        heard(BluetoothSighting(id: PretendStrap.id, names: ["Pretend Strap"], manufacturerData: [0x0F0F: Data([1, 0xAB])]))
    }

    func stopScan() {}
    func link(to id: UUID) -> BluetoothLink? { id == PretendStrap.id ? strapLink : nil }
}

@MainActor
final class PretendStrap: BluetoothHardware {
    static let id = UUID(uuidString: "6B2D3B4E-1111-4A2B-9C00-000000000001")!
    var onDisconnect: (() -> Void)?
    var onServicesChanged: (() -> Void)?
    var onNotify: ((GATTCharacteristic, Data) -> Void)?

    /// Leaves connections hanging, as a device out of range does.
    var isAway = false
    private(set) var isConnected = false
    private(set) var written: [(data: Data, answered: Bool)] = []
    private(set) var notifying: Set<String> = []
    private var connectDone: ((DeviceProblem?) -> Void)?
    private var services: [GATTService] = []

    static let echoService = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
    private static let echoIn = "6e400002-b5a3-f393-e0a9-e50e24dcca9e", echoOut = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"

    private static func make() -> [GATTService] {
        let config = { GATTDescriptor(BluetoothID.full("2902")) }
        return [
            GATTService(BluetoothID.full("180d"), [
                GATTCharacteristic(BluetoothID.full("2a37"), .notify, [config(), GATTDescriptor(BluetoothID.full("2901"))]),
                GATTCharacteristic(BluetoothID.full("2a38"), .read),
                GATTCharacteristic(BluetoothID.full("2a39"), .write),
            ]),
            GATTService(BluetoothID.full("180a"), [
                GATTCharacteristic(BluetoothID.full("2a29"), .read), GATTCharacteristic(BluetoothID.full("2a25"), .read),
            ]),
            GATTService(BluetoothID.full("1812"), [GATTCharacteristic(BluetoothID.full("2a4d"), [.read, .notify])]),
            GATTService(echoService, [
                GATTCharacteristic(echoIn, [.write, .writeWithoutResponse]), GATTCharacteristic(echoOut, .notify, [config()]),
            ]),
        ]
    }

    private func later(_ work: @escaping @MainActor @Sendable () -> Void) { DispatchQueue.main.async { work() } }

    func connect(done: @escaping (DeviceProblem?) -> Void) {
        guard !isAway else { return connectDone = done }
        later { [self] in
            isConnected = true
            services = Self.make()
            done(nil)
        }
    }

    func disconnect() {
        connectDone?(.bluetoothConnectFailed)
        connectDone = nil
        (isConnected, notifying) = (false, [])
    }

    /// Out of range, or its battery ran out.
    func vanish() {
        disconnect()
        onDisconnect?()
    }

    func beat(_ rate: UInt8) { notify(BluetoothID.full("2a37"), Data([0, rate])) }

    private func notify(_ uuid: String, _ data: Data) {
        guard notifying.contains(uuid), let one = services.flatMap(\.characteristics).first(where: { $0.uuid == uuid }) else { return }
        onNotify?(one, data)
    }

    func discover(done: @escaping ([GATTService]?) -> Void) { later { [self] in done(isConnected ? services : nil) } }

    func read(_ characteristic: GATTCharacteristic, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        later { [self] in
            guard isConnected else { return done(.failure(.bluetoothOutOfRange)) }
            done(.success(characteristic.uuid == BluetoothID.full("2a38") ? Data([1]) : Data("Tuff".utf8)))
        }
    }

    func write(_ data: Data, to characteristic: GATTCharacteristic, response: Bool, done: @escaping (DeviceProblem?) -> Void) {
        written.append((data, response))
        // Long enough for the page to ask for more meanwhile.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [self] in
            done(isConnected ? nil : .bluetoothOutOfRange)
            if characteristic.uuid == Self.echoIn { notify(Self.echoOut, data) }
        }
    }

    func setNotifying(_ on: Bool, _ characteristic: GATTCharacteristic, done: @escaping (DeviceProblem?) -> Void) {
        later { [self] in
            guard isConnected else { return done(.bluetoothOutOfRange) }
            if on { notifying.insert(characteristic.uuid) } else { notifying.remove(characteristic.uuid) }
            // The first value comes along with the answer.
            if on, characteristic.uuid == BluetoothID.full("2a37") { later { self.beat(60) } }
            done(nil)
        }
    }

    func read(_ descriptor: GATTDescriptor, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        later { done(.success(descriptor.uuid == BluetoothID.full("2901") ? Data("Heart rate".utf8) : Data([1, 0]))) }
    }

    func write(_ data: Data, to descriptor: GATTDescriptor, done: @escaping (DeviceProblem?) -> Void) { later { done(nil) } }
}
#endif
