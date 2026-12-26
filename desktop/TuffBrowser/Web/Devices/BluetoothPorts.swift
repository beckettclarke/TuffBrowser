import CoreBluetooth
import Foundation
import IOBluetooth

/// A service of a paired Bluetooth device that is a stream of bytes, which Web Serial counts as a serial port.
struct BluetoothPort: Hashable {
    /// The Serial Port Profile's, the one service every site may be shown, as in Chrome.
    static let standardService = "00001101-0000-1000-8000-00805f9b34fb"

    let address: String
    /// What kind of service it is: a full UUID, in lowercase.
    let service: String
    let deviceName: String
    var serviceName: String?
    var isConnected = false
}

/// The Mac's paired devices, or something that plays their part. Main thread only.
protocol BluetoothPortSource: AnyObject {
    /// Whether asking for `ports()` brings up no question from macOS.
    var isAllowed: Bool { get }
    /// Told when a device connects to the Mac or leaves it.
    var onChange: (() -> Void)? { get set }
    func ports() -> [BluetoothPort]
    func open(_ port: BluetoothPort, done: @escaping (BluetoothChannel?) -> Void)
}

/// An open stream to a device. Main thread only.
protocol BluetoothChannel: AnyObject {
    /// The most bytes `send` takes at once.
    var most: Int { get }
    var onData: ((Data) -> Void)? { get set }
    /// The device ended it.
    var onClose: (() -> Void)? { get set }
    /// One at a time.
    func send(_ data: Data, done: @escaping (_ sent: Bool) -> Void)
    func close()
}

/// Serial ports over Bluetooth, as devices for `DeviceRegistry`. macOS makes a `/dev/cu.…` for a paired device's
/// standard port, so these are only looked for when a site names a Bluetooth service or was given one before:
/// nobody flashing over USB is asked about Bluetooth. Main thread only.
final class BluetoothPorts {
    static let shared = BluetoothPorts()

    /// Tests never use the Mac's own.
    static var source: BluetoothPortSource = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_BLUETOOTH_TEST"] != nil || hostingTests { return PretendPorts() }
        #endif
        return PairedPorts()
    }()

    private struct Key: Hashable { let address, service: String }
    private var ids: [Key: UInt64] = [:]
    private var open: [Key: BluetoothPipe] = [:]
    private var opening: Set<Key> = []

    /// What is paired now. A port keeps its ID until Tuff quits.
    func attached() -> [AttachedDevice] {
        Self.source.ports().map { port in
            let key = Key(address: port.address, service: port.service)
            // Out of the way of macOS's IDs, which count up from 2^32.
            let id = ids[key] ?? 1 << 63 | UInt64(ids.count)
            ids[key] = id
            return AttachedDevice(
                id: id, kind: .serial, physicalID: id, vendorID: nil, productID: nil,
                serialNumber: port.address, name: port.deviceName, bluetooth: port
            )
        }
    }

    /// Connects to a port. Like a wired one, it can only be open once.
    func open(_ port: BluetoothPort, done: @escaping (Result<SerialConnection, SerialConnection.Failure>) -> Void) {
        let key = Key(address: port.address, service: port.service)
        guard open[key] == nil, opening.insert(key).inserted else { return done(.failure(.couldNotOpen)) }
        Self.source.open(port) { [self] channel in
            opening.remove(key)
            guard let channel, let pipe = BluetoothPipe(channel, onEnd: { [weak self] in self?.open[key] = nil }) else {
                channel?.close()
                return done(.failure(.couldNotOpen))
            }
            open[key] = pipe
            done(.success(SerialConnection(over: pipe)))
        }
    }
}

/// Joins a channel to a socket, whose other end `SerialConnection` reads and writes as it does a wired port.
/// What the page writes waits in the socket until the device has taken what came before.
final class BluetoothPipe: SerialWire {
    /// The page's end. `SerialConnection` closes it.
    let descriptor: Int32
    private let mine: Int32
    private let channel: BluetoothChannel
    private let onEnd: () -> Void
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var isSending = false
    /// From the device, for a page that is slow to read.
    private var waiting = Data()
    private var isDeviceGone = false

    /// Around everything that takes bytes out of the socket.
    private let lock = NSLock()
    private var underWay = 0
    private var isOver = false

    init?(_ channel: BluetoothChannel, onEnd: @escaping () -> Void) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return nil }
        for end in ends {
            var on: Int32 = 1
            setsockopt(end, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(end, F_SETFL, O_NONBLOCK)
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
        }
        (mine, descriptor, self.channel, self.onEnd) = (ends[0], ends[1], channel, onEnd)
        let reader = DispatchSource.makeReadSource(fileDescriptor: mine, queue: .main)
        reader.setEventHandler { [weak self] in self?.pump() }
        reader.setCancelHandler { [mine] in Darwin.close(mine) }
        self.reader = reader
        reader.resume()
        channel.onData = { [weak self] data in
            self?.waiting.append(data)
            self?.deliver()
        }
        channel.onClose = { [weak self] in
            self?.isDeviceGone = true
            self?.deliver()
        }
    }

    // MARK: To the device

    private func pump() {
        guard !isSending, reader != nil else { return }
        var buffer = [UInt8](repeating: 0, count: max(1, channel.most))
        let count = lock.withLock {
            let count = read(mine, &buffer, buffer.count)
            underWay = max(0, count)
            return count
        }
        // Nothing yet, or dropped since the source fired.
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return end() }
        isSending = true
        reader?.suspend()
        channel.send(Data(buffer[0..<count])) { [self] sent in
            lock.withLock { underWay = 0 }
            guard isSending else { return }
            isSending = false
            reader?.resume()
            if !sent { end() }
        }
    }

    var unsent: Int {
        lock.withLock {
            var left: Int32 = 0
            guard !isOver, ioctl(mine, 0x4004_667F /* FIONREAD */, &left) == 0 else { return 0 }
            return Int(left) + underWay
        }
    }

    func dropUnsent() {
        lock.withLock {
            guard !isOver else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while read(mine, &buffer, buffer.count) > 0 {}
        }
    }

    func close(done: @escaping () -> Void) {
        DispatchQueue.main.async { [self] in
            end()
            done()
        }
    }

    // MARK: From the device

    private func deliver() {
        guard reader != nil else { return }
        while !waiting.isEmpty {
            let count = waiting.withUnsafeBytes { write(mine, $0.baseAddress, $0.count) }
            if count > 0 {
                waiting = Data(waiting.dropFirst(count))
            } else if errno == EAGAIN {
                return waitForRoom()
            } else if errno != EINTR {
                return end()
            }
        }
        writer?.cancel()
        writer = nil
        if isDeviceGone { end() }
    }

    private func waitForRoom() {
        guard writer == nil else { return }
        // A descriptor of its own, as each source closes the one it has.
        let copy = dup(mine)
        guard copy >= 0 else { return end() }
        let writer = DispatchSource.makeWriteSource(fileDescriptor: copy, queue: .main)
        writer.setEventHandler { [weak self] in self?.deliver() }
        writer.setCancelHandler { Darwin.close(copy) }
        self.writer = writer
        writer.resume()
    }

    private func end() {
        guard let reader else { return }
        self.reader = nil
        lock.withLock { isOver = true }
        if isSending {
            isSending = false
            reader.resume()
        }
        reader.cancel()
        writer?.cancel()
        writer = nil
        (channel.onData, channel.onClose) = (nil, nil)
        channel.close()
        onEnd()
    }
}

// MARK: - The Mac's own

/// The devices paired with this Mac, through IOBluetooth (CoreBluetooth has no classic Bluetooth).
final class PairedPorts: NSObject, BluetoothPortSource {
    var onChange: (() -> Void)?
    private var isWatching = false
    private var leaving: [String: IOBluetoothUserNotification] = [:]

    var isAllowed: Bool { CBManager.authorization == .allowedAlways }

    func ports() -> [BluetoothPort] {
        if !isWatching {
            isWatching = true
            IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(connected(_:device:)))
        }
        return (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).flatMap { device -> [BluetoothPort] in
            guard let address = device.addressString else { return [] }
            let isConnected = device.isConnected()
            if isConnected { watchLeaving(device, address) }
            var seen: Set<String> = []
            // As the device described itself when it was last asked, so nothing is sent to it here.
            return (device.services as? [IOBluetoothSDPServiceRecord] ?? []).flatMap { record -> [BluetoothPort] in
                guard Self.channel(of: record) != nil else { return [] }
                return Self.kinds(of: record).filter { seen.insert($0).inserted }.map {
                    BluetoothPort(
                        address: address, service: $0, deviceName: device.name ?? address,
                        serviceName: record.getServiceName(), isConnected: isConnected
                    )
                }
            }
        }
    }

    func open(_ port: BluetoothPort, done: @escaping (BluetoothChannel?) -> Void) {
        guard let device = IOBluetoothDevice(addressString: port.address) else { return done(nil) }
        RFCOMMChannel.open(device, service: port.service, done: done)
    }

    static func channel(of record: IOBluetoothSDPServiceRecord) -> BluetoothRFCOMMChannelID? {
        var channel: BluetoothRFCOMMChannelID = 0
        return record.getRFCOMMChannelID(&channel) == kIOReturnSuccess ? channel : nil
    }

    /// The record's service class IDs, as full UUIDs.
    static func kinds(of record: IOBluetoothSDPServiceRecord) -> [String] {
        let serviceClassIDList: BluetoothSDPServiceAttributeID = 1
        guard let value = record.getAttributeDataElement(serviceClassIDList) else { return [] }
        // A list, though some devices give just the one.
        return (value.getArrayValue() as? [IOBluetoothSDPDataElement] ?? [value]).compactMap { element in
            guard let id = element.getUUIDValue()?.getWithLength(16) as Data?, id.count == 16 else { return nil }
            return id.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
        }
    }

    private func watchLeaving(_ device: IOBluetoothDevice, _ address: String) {
        guard leaving[address] == nil else { return }
        leaving[address] = device.register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:)))
    }

    @objc private func connected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) { onChange?() }

    @objc private func disconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        notification.unregister()
        if let address = device.addressString { leaving[address] = nil }
        onChange?()
    }
}

/// One RFCOMM channel, Bluetooth's serial cable.
private final class RFCOMMChannel: NSObject, BluetoothChannel, IOBluetoothRFCOMMChannelDelegate {
    var onData: ((Data) -> Void)?
    var onClose: (() -> Void)?
    private let service: String
    private var opened: ((BluetoothChannel?) -> Void)?
    private var channel: IOBluetoothRFCOMMChannel?
    /// Kept where it is until macOS has sent it.
    private var sending: (bytes: UnsafeMutableRawPointer, done: (Bool) -> Void)?
    /// IOBluetooth doesn't hold on to those it calls.
    private static var alive: Set<RFCOMMChannel> = []

    static func open(_ device: IOBluetoothDevice, service: String, done: @escaping (BluetoothChannel?) -> Void) {
        let channel = RFCOMMChannel(service: service, opened: done)
        alive.insert(channel)
        // The channel a service is on can change each time the device starts, so it is asked again.
        if device.performSDPQuery(channel) != kIOReturnSuccess { channel.finishOpening(false) }
    }

    private init(service: String, opened: @escaping (BluetoothChannel?) -> Void) {
        (self.service, self.opened) = (service, opened)
    }

    @objc func sdpQueryComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        guard opened != nil, channel == nil else { return }
        let record = (device.services as? [IOBluetoothSDPServiceRecord] ?? []).first {
            PairedPorts.channel(of: $0) != nil && PairedPorts.kinds(of: $0).contains(service)
        }
        guard status == kIOReturnSuccess, let id = record.flatMap(PairedPorts.channel),
              device.openRFCOMMChannelAsync(&channel, withChannelID: id, delegate: self) == kIOReturnSuccess else { return finishOpening(false) }
    }

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        if status == kIOReturnSuccess { self.channel = channel }
        finishOpening(status == kIOReturnSuccess)
    }

    private func finishOpening(_ fine: Bool) {
        guard let opened else { return }
        self.opened = nil
        if !fine { close() }
        opened(fine ? self : nil)
    }

    var most: Int { Int(channel?.getMTU() ?? 127) }

    func send(_ data: Data, done: @escaping (Bool) -> Void) {
        guard let channel, sending == nil else { return done(false) }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: data.count, alignment: 1)
        data.withUnsafeBytes { bytes.copyMemory(from: $0.baseAddress!, byteCount: data.count) }
        sending = (bytes, done)
        if channel.writeAsync(bytes, length: UInt16(data.count), refcon: nil) != kIOReturnSuccess { finishSending(false) }
    }

    func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        finishSending(status == kIOReturnSuccess)
    }

    private func finishSending(_ sent: Bool) {
        guard let sending else { return }
        self.sending = nil
        sending.bytes.deallocate()
        sending.done(sent)
    }

    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel!, data: UnsafeMutableRawPointer!, length: Int) {
        onData?(Data(bytes: data, count: length))
    }

    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        finishOpening(false)
        onClose?()
        finishSending(false)
        letGo()
    }

    func close() {
        if let channel, channel.isOpen() {
            // Heard of in `rfcommChannelClosed`, which lets go of this.
            channel.close()
        } else {
            letGo()
        }
    }

    private func letGo() {
        channel?.setDelegate(nil)
        Self.alive.remove(self)
    }
}

// MARK: - For tests

#if DEBUG
/// A paired printer that isn't there, for tests and `TUFF_BLUETOOTH_TEST=1`: it has the standard serial port and one of its own, and
/// echoes with `re:` in front.
final class PretendPorts: BluetoothPortSource {
    static let address = "00-11-22-33-44-55", service = "0000beef-0000-1000-8000-00805f9b34fb"
    var isAllowed = true
    var onChange: (() -> Void)?
    var isPaired = true { didSet { onChange?() } }
    var isConnected = false { didSet { if isConnected != oldValue { onChange?() } } }
    /// Leaves what it is sent unanswered and unfinished, as a device out of paper does.
    var isStuck = false
    private(set) var channel: Channel?

    func ports() -> [BluetoothPort] {
        guard isPaired else { return [] }
        return [(BluetoothPort.standardService, "Serial Port"), (Self.service, nil)].map {
            BluetoothPort(address: Self.address, service: $0.0, deviceName: "Pretend Printer", serviceName: $0.1, isConnected: isConnected)
        }
    }

    func open(_ port: BluetoothPort, done: @escaping (BluetoothChannel?) -> Void) {
        DispatchQueue.main.async { [self] in
            guard isPaired else { return done(nil) }
            isConnected = true
            let channel = Channel(self)
            self.channel = channel
            done(channel)
        }
    }

    final class Channel: BluetoothChannel {
        let most = 100
        var onData: ((Data) -> Void)?
        var onClose: (() -> Void)?
        private(set) var isClosed = false
        private(set) var heard = Data()
        private weak var printer: PretendPorts?

        init(_ printer: PretendPorts) { self.printer = printer }

        func send(_ data: Data, done: @escaping (Bool) -> Void) {
            guard printer?.isStuck == false else { return }
            DispatchQueue.main.async { [self] in
                heard.append(data)
                done(true)
                onData?(Data("re:".utf8) + data)
            }
        }

        func close() {
            isClosed = true
            printer?.isConnected = false
        }
    }
}
#endif
