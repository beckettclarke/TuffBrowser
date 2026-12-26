import Foundation
import IOKit
import IOKit.hid

/// An open HID device: sends its reports and collects the ones it sends.
final class HIDConnection {
    struct Input { let id: UInt8; let data: Data }

    enum Failure: Error {
        case couldNotOpen
        /// macOS wants the user's say-so first (Privacy & Security → Input Monitoring): the
        /// device is also a keyboard.
        case needsInputMonitoring
    }

    private static let mostWaiting = 2048

    private let device: IOHIDDevice
    private let access: HIDAccess
    private let sendQueue = DispatchQueue(label: "Tuff.HID.send", qos: .userInitiated)
    private let inputQueue = DispatchQueue(label: "Tuff.HID.input", qos: .userInteractive)
    private let buffer: UnsafeMutablePointer<UInt8>
    private let bufferSize: Int

    // On `sendQueue`.
    private var sendClosed = false

    // On `inputQueue`.
    private var waiting: [Input] = []
    private var reader: (([Input]?) -> Void)?
    private var ended = false
    private var closed = false
    private var closeWaiters: [() -> Void] = []

    /// Opens the device off the main thread; `done` is called on the main one.
    static func open(id: UInt64, access: HIDAccess, done: @escaping (Result<HIDConnection, Failure>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = open(id: id, access: access)
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func open(id: UInt64, access: HIDAccess) -> Result<HIDConnection, Failure> {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { return .failure(.couldNotOpen) }
        defer { IOObjectRelease(service) }
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { return .failure(.couldNotOpen) }
        switch IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) {
        case kIOReturnSuccess: return .success(HIDConnection(device, access: access))
        case kIOReturnNotPermitted: return .failure(.needsInputMonitoring)
        default: return .failure(.couldNotOpen)
        }
    }

    private init(_ device: IOHIDDevice, access: HIDAccess) {
        self.device = device
        self.access = access
        let size = IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int ?? 0
        bufferSize = max(64, min(size, 1 << 16)) + 1
        buffer = .allocate(capacity: bufferSize)
        buffer.initialize(repeating: 0, count: bufferSize)
        // Kept alive until macOS says it is done with the device (the cancel handler).
        let me = Unmanaged.passRetained(self)
        IOHIDDeviceRegisterInputReportCallback(device, buffer, bufferSize, { context, result, _, _, id, bytes, count in
            guard let context, result == kIOReturnSuccess, count > 0 else { return }
            Unmanaged<HIDConnection>.fromOpaque(context).takeUnretainedValue()
                .receive(id: UInt8(truncatingIfNeeded: id), Data(bytes: bytes, count: count))
        }, me.toOpaque())
        IOHIDDeviceSetDispatchQueue(device, inputQueue)
        IOHIDDeviceSetCancelHandler(device) {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            let connection = me.takeUnretainedValue()
            connection.closed = true
            let waiters = connection.closeWaiters
            connection.closeWaiters = []
            waiters.forEach { $0() }
            me.release()
        }
        IOHIDDeviceActivate(device)
    }

    deinit { buffer.deallocate() }

    // MARK: Input

    private func receive(id: UInt8, _ bytes: Data) {
        guard !ended, access.allows(.input, id: id) else { return }
        // Numbered reports arrive with their number in front.
        let input = Input(id: id, data: id != 0 ? Data(bytes.dropFirst()) : bytes)
        // Nobody is reading: the newest ones matter.
        if waiting.count >= Self.mostWaiting { waiting.removeFirst(Self.mostWaiting / 4) }
        waiting.append(input)
        deliver()
    }

    /// The reports that have come in, once there are any; nil when the device closes.
    func read(reply: @escaping ([Input]?) -> Void) {
        inputQueue.async { [self] in
            reader?([])
            reader = reply
            deliver()
        }
    }

    private func deliver() {
        guard let reader, ended || !waiting.isEmpty else { return }
        self.reader = nil
        let inputs = waiting
        waiting = []
        reader(ended ? nil : inputs)
    }

    // MARK: Reports from the page

    func send(_ kind: HIDCollection.ReportKind, id: UInt8, data: Data, reply: @escaping (Bool) -> Void) {
        sendQueue.async { [self] in
            guard !sendClosed, access.allows(kind, id: id) else { return reply(false) }
            let bytes = id != 0 ? Data([id]) + data : data
            let type = kind == .feature ? kIOHIDReportTypeFeature : kIOHIDReportTypeOutput
            let result: IOReturn
            if bytes.isEmpty {
                var empty: UInt8 = 0
                result = IOHIDDeviceSetReport(device, type, CFIndex(id), &empty, 0)
            } else {
                result = bytes.withUnsafeBytes { raw -> IOReturn in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return kIOReturnBadArgument }
                    return IOHIDDeviceSetReport(device, type, CFIndex(id), base, bytes.count)
                }
            }
            reply(result == kIOReturnSuccess)
        }
    }

    /// A feature report, its number first when the device numbers them (as Chrome gives it).
    func feature(id: UInt8, reply: @escaping (Data?) -> Void) {
        sendQueue.async { [self] in
            guard !sendClosed, access.allows(.feature, id: id) else { return reply(nil) }
            let declared = access.reportLength(.feature, id: id) ?? 0
            let length: Int
            if declared > 0 {
                length = min(declared, 1 << 16) + (id != 0 ? 1 : 0)
            } else {
                let most = IOHIDDeviceGetProperty(device, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int ?? 0
                length = max(1, min(most > 0 ? most : 64, 1 << 16)) + (id != 0 ? 1 : 0)
            }
            var bytes = [UInt8](repeating: 0, count: length)
            bytes[0] = id
            var count = CFIndex(bytes.count)
            let result = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(id), &bytes, &count)
            reply(result == kIOReturnSuccess ? Data(bytes.prefix(max(0, count))) : nil)
        }
    }

    // MARK: Ending

    func close(done: @escaping () -> Void = {}) {
        // After the reports already on their way; `done` runs only once `IOHIDDeviceClose` finishes.
        sendQueue.async { [self] in
            sendClosed = true
            inputQueue.async { [self] in
                if closed { return done() }
                closeWaiters.append(done)
                if !ended {
                    ended = true
                    deliver()
                    IOHIDDeviceCancel(device)
                }
            }
        }
    }
}
