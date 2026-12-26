import CoreBluetooth

/// The Mac's Bluetooth, through CoreBluetooth. Everything happens on the main thread.
@MainActor
final class CoreRadio: NSObject, BluetoothRadio {
    var onState: (() -> Void)?
    private var central: CBCentralManager?
    private var links: [UUID: (link: BluetoothLink, hardware: CoreHardware)] = [:]
    private var scanning: (services: Set<String>, heard: (BluetoothSighting) -> Void)?

    var state: BluetoothRadioState {
        guard let central else { return CBManager.authorization == .denied ? .denied : .starting }
        return switch central.state {
        case .poweredOn: .on
        case .poweredOff: .off
        case .unauthorized: .denied
        case .unsupported: .unsupported
        default: .starting
        }
    }

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    func scan(for services: Set<String>, heard: @escaping (BluetoothSighting) -> Void) {
        scanning = (services, heard)
        start()
        beginScanning()
    }

    func stopScan() {
        scanning = nil
        if central?.state == .poweredOn { central?.stopScan() }
    }

    private func beginScanning() {
        guard let central, central.state == .poweredOn, let scanning else { return }
        for service in scanning.services {
            for device in central.retrieveConnectedPeripherals(withServices: [CBUUID(string: service)]) {
                _ = hardware(for: device)
                scanning.heard(BluetoothSighting(id: device.identifier, names: [device.name].compactMap { $0 }, services: [service], isConnected: true))
            }
        }
        // Again and again: a name or a service can come in a later advertisement.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func hardware(for device: CBPeripheral) -> CoreHardware {
        if let known = links[device.identifier], known.hardware.device === device { return known.hardware }
        let hardware = CoreHardware(device: device, central: central!)
        links[device.identifier] = (BluetoothLink(id: device.identifier, hardware: hardware), hardware)
        return hardware
    }

    func link(to id: UUID) -> BluetoothLink? {
        if let known = links[id] { return known.link }
        guard let device = central?.retrievePeripherals(withIdentifiers: [id]).first else { return nil }
        _ = hardware(for: device)
        return links[id]?.link
    }
}

extension CoreRadio: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            beginScanning()
        } else if central.state != .unknown {
            // Turning Bluetooth off ends every connection, not always with word of each.
            links.values.forEach { $0.hardware.disconnected() }
        }
        onState?()
    }

    func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData data: [String: Any], rssi: NSNumber) {
        guard let scanning else { return }
        // Kept, or CoreBluetooth forgets the device before the user has picked it.
        if links[device.identifier]?.link.isConnected != true { _ = hardware(for: device) }
        var heard = BluetoothSighting(id: device.identifier)
        heard.names = [data[CBAdvertisementDataLocalNameKey] as? String, device.name].compactMap { $0 }
        for key in [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey] {
            heard.services.formUnion((data[key] as? [CBUUID] ?? []).map(BluetoothID.full))
        }
        if let made = data[CBAdvertisementDataManufacturerDataKey] as? Data, made.count >= 2 {
            let bytes = [UInt8](made)
            heard.manufacturerData[Int(bytes[0]) | Int(bytes[1]) << 8] = Data(bytes.dropFirst(2))
        }
        scanning.heard(heard)
    }

    func centralManager(_ central: CBCentralManager, didConnect device: CBPeripheral) {
        links[device.identifier]?.hardware.connected()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect device: CBPeripheral, error: Error?) {
        links[device.identifier]?.hardware.failedToConnect(error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral device: CBPeripheral, error: Error?) {
        links[device.identifier]?.hardware.disconnected()
    }
}

/// One `CBPeripheral`.
@MainActor
private final class CoreHardware: NSObject, BluetoothHardware {
    let device: CBPeripheral
    private weak var central: CBCentralManager?
    var onDisconnect: (() -> Void)?
    var onServicesChanged: (() -> Void)?
    var onNotify: ((GATTCharacteristic, Data) -> Void)?

    private var connectDone: ((DeviceProblem?) -> Void)?
    /// Called off, and not over yet.
    private var isCancelling = false
    private var discovery: (done: ([GATTService]?) -> Void, left: Int)?
    private var characteristics: [ObjectIdentifier: GATTCharacteristic] = [:]
    private var reads: [ObjectIdentifier: (Result<Data, DeviceProblem>) -> Void] = [:]
    private var writes: [ObjectIdentifier: (DeviceProblem?) -> Void] = [:]
    private var switches: [ObjectIdentifier: (DeviceProblem?) -> Void] = [:]
    /// Unanswered writes, held until CoreBluetooth has room: it drops what it hasn't.
    private var unanswered: [(data: Data, characteristic: CBCharacteristic, done: (DeviceProblem?) -> Void)] = []
    private var sent = 0

    init(device: CBPeripheral, central: CBCentralManager) {
        (self.device, self.central) = (device, central)
        super.init()
        device.delegate = self
    }

    // MARK: Connecting

    func connect(done: @escaping (DeviceProblem?) -> Void) {
        guard let central, central.state == .poweredOn else { return done(.bluetoothOutOfRange) }
        connectDone = done
        if !isCancelling { central.connect(device) }
    }

    func disconnect() {
        let waiting = connectDone
        connectDone = nil
        if device.state != .disconnected {
            isCancelling = true
            if central?.state == .poweredOn { central?.cancelPeripheralConnection(device) }
        }
        finishAll()
        waiting?(.bluetoothConnectFailed)
    }

    func connected() {
        let done = connectDone
        connectDone = nil
        if done == nil { central?.cancelPeripheralConnection(device) }
        done?(nil)
    }

    func failedToConnect(_ error: Error?) {
        isCancelling = false
        let done = connectDone
        connectDone = nil
        let isPairing = [CBError.Code.peerRemovedPairingInformation, .encryptionTimedOut].contains((error as? CBError)?.code)
        done?(isPairing ? .bluetoothPairingFailed : .bluetoothConnectFailed)
    }

    func disconnected() {
        finishAll()
        onDisconnect?()
        guard connectDone != nil else { return isCancelling = false }
        if isCancelling, central?.state == .poweredOn {
            // Wanted again since.
            isCancelling = false
            central?.connect(device)
        } else {
            failedToConnect(nil)
        }
    }

    private func finishAll() {
        let (reads, writes, held, discovery) = (reads, Array(writes.values) + switches.values, unanswered, discovery)
        (self.reads, self.writes, switches, unanswered, self.discovery, characteristics) = ([:], [:], [:], [], nil, [:])
        reads.values.forEach { $0(.failure(.bluetoothOutOfRange)) }
        writes.forEach { $0(.bluetoothOutOfRange) }
        held.forEach { $0.done(.bluetoothOutOfRange) }
        discovery?.done(nil)
    }

    // MARK: What it has

    func discover(done: @escaping ([GATTService]?) -> Void) {
        guard device.state == .connected else { return done(nil) }
        discovery = (done, 1)
        device.discoverServices(nil)
    }

    /// Services, then the characteristics of each, then the descriptors of each of those.
    private func step(more: Int) {
        guard let left = discovery?.left else { return }
        discovery?.left = left - 1 + more
        guard discovery?.left == 0, let done = discovery?.done else { return }
        discovery = nil
        done((device.services ?? []).filter(\.isPrimary).map { service in
            GATTService(BluetoothID.full(service.uuid), (service.characteristics ?? []).map { native in
                let made = GATTCharacteristic(
                    BluetoothID.full(native.uuid), native.properties,
                    (native.descriptors ?? []).map { GATTDescriptor(BluetoothID.full($0.uuid), native: $0) }, native: native
                )
                characteristics[ObjectIdentifier(native)] = made
                return made
            })
        })
    }

    // MARK: Values

    func read(_ characteristic: GATTCharacteristic, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        guard device.state == .connected, let native = characteristic.native else { return done(.failure(.bluetoothOutOfRange)) }
        reads[ObjectIdentifier(native)] = done
        device.readValue(for: native)
    }

    func write(_ data: Data, to characteristic: GATTCharacteristic, response: Bool, done: @escaping (DeviceProblem?) -> Void) {
        guard device.state == .connected, let native = characteristic.native else { return done(.bluetoothOutOfRange) }
        if response {
            writes[ObjectIdentifier(native)] = done
            device.writeValue(data, for: native, type: .withResponse)
        } else {
            unanswered.append((data, native, done))
            sendUnanswered()
            guard !unanswered.isEmpty else { return }
            // In case word of there being room again never comes.
            let sent = sent
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.sent == sent, !unanswered.isEmpty else { return }
                sendUnanswered(anyway: true)
            }
        }
    }

    private func sendUnanswered(anyway: Bool = false) {
        var anyway = anyway
        while !unanswered.isEmpty, anyway || device.canSendWriteWithoutResponse {
            anyway = false
            let next = unanswered.removeFirst()
            sent += 1
            device.writeValue(next.data, for: next.characteristic, type: .withoutResponse)
            next.done(nil)
        }
    }

    func setNotifying(_ on: Bool, _ characteristic: GATTCharacteristic, done: @escaping (DeviceProblem?) -> Void) {
        guard device.state == .connected, let native = characteristic.native else { return done(.bluetoothOutOfRange) }
        switches[ObjectIdentifier(native)] = done
        device.setNotifyValue(on, for: native)
    }

    func read(_ descriptor: GATTDescriptor, done: @escaping (Result<Data, DeviceProblem>) -> Void) {
        guard device.state == .connected, let native = descriptor.native else { return done(.failure(.bluetoothOutOfRange)) }
        reads[ObjectIdentifier(native)] = done
        device.readValue(for: native)
    }

    func write(_ data: Data, to descriptor: GATTDescriptor, done: @escaping (DeviceProblem?) -> Void) {
        guard device.state == .connected, let native = descriptor.native else { return done(.bluetoothOutOfRange) }
        // CoreBluetooth raises an exception for this one; `setNotifying` is the way to it.
        guard descriptor.uuid != BluetoothID.full("2902") else { return done(.bluetoothNotPermitted) }
        writes[ObjectIdentifier(native)] = done
        device.writeValue(data, for: native)
    }

    private static func problem(_ error: Error?) -> DeviceProblem? {
        guard let error else { return nil }
        guard let code = (error as? CBATTError)?.code else { return .bluetoothFailed }
        return switch code {
        case .readNotPermitted, .writeNotPermitted: .bluetoothNotPermitted
        case .requestNotSupported: .bluetoothNotSupported
        case .insufficientAuthorization: .bluetoothNotAuthorized
        case .insufficientAuthentication, .insufficientEncryption, .insufficientEncryptionKeySize: .bluetoothNotPaired
        case .invalidOffset, .invalidAttributeValueLength: .bluetoothBadLength
        default: .bluetoothFailed
        }
    }

    /// CoreBluetooth turns the descriptors it knows into objects; pages get the bytes.
    static func bytes(of value: Any?) -> Data {
        switch value {
        case let data as Data: data
        case let text as String: Data(text.utf8)
        case let number as NSNumber: withUnsafeBytes(of: number.uint16Value.littleEndian) { Data($0) }
        default: Data()
        }
    }
}

extension CoreHardware: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ device: CBPeripheral, didDiscoverServices error: Error?) {
        let services = device.services ?? []
        services.forEach { device.discoverCharacteristics(nil, for: $0) }
        step(more: services.count)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let found = service.characteristics ?? []
        found.forEach { device.discoverDescriptors(for: $0) }
        step(more: found.count)
    }

    func peripheral(_ device: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        step(more: 0)
    }

    func peripheral(_ device: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        onServicesChanged?()
        // Being looked at right now: from the start.
        if let done = discovery?.done { discover(done: done) }
    }

    /// The answer to a read and a notification look the same: whoever asked is served first, as Chrome does.
    func peripheral(_ device: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let key = ObjectIdentifier(characteristic), data = characteristic.value ?? Data()
        if let done = reads.removeValue(forKey: key) {
            done(Self.problem(error).map(Result.failure) ?? .success(data))
        } else if error == nil, let known = characteristics[key] {
            onNotify?(known, data)
        }
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writes.removeValue(forKey: ObjectIdentifier(characteristic))?(Self.problem(error))
    }

    func peripheral(_ device: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        switches.removeValue(forKey: ObjectIdentifier(characteristic))?(Self.problem(error))
    }

    func peripheral(_ device: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        reads.removeValue(forKey: ObjectIdentifier(descriptor))?(Self.problem(error).map(Result.failure) ?? .success(Self.bytes(of: descriptor.value)))
    }

    func peripheral(_ device: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        writes.removeValue(forKey: ObjectIdentifier(descriptor))?(Self.problem(error))
    }

    func peripheralIsReady(toSendWriteWithoutResponse device: CBPeripheral) { sendUnanswered() }
}
