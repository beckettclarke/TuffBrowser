import Foundation
import IOKit
import IOKit.usb
import IOKit.usb.IOUSBLib

/// A real USB device, through IOUSBLib, used the way libusb (and so Chrome) uses it on a Mac.
///
/// Apple's newer IOUSBHost framework isn't used: it only shows a device's descriptors after taking
/// the whole device for itself, which fails for any device macOS has a driver on.
final class USBDeviceIO: USBHardware {
    private typealias Device = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceInterface500>>
    private typealias Interface = UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface500>>

    private struct Claimed {
        let interface: Interface
        let source: CFRunLoopSource
        /// Its endpoints' addresses, in the order of IOUSBLib's pipe numbers, which start at 1.
        var pipes: [UInt8] = []
        let underWay = DispatchGroup()
    }

    private let id: UInt64
    private let configurations: [USBConfiguration]
    private var device: Device?
    private var source: CFRunLoopSource?
    /// Whether macOS let Tuff have the device itself. Without it, the interfaces no driver holds
    /// can still be claimed.
    private var isOwner = false
    private var claimed: [Int: Claimed] = [:]
    private let underWay = DispatchGroup()

    init(id: UInt64, configurations: [USBConfiguration]) {
        self.id = id
        self.configurations = configurations
    }

    deinit { close() }

    // MARK: Descriptors

    /// The device's configurations as macOS read them when it was plugged in. Doesn't open it.
    static func configurations(of service: io_service_t) -> [Data] {
        guard let device = makeDevice(service) else { return [] }
        defer { _ = device.pointee.pointee.Release(device) }
        var count: UInt8 = 0
        guard device.pointee.pointee.GetNumberOfConfigurations(device, &count) == kIOReturnSuccess else { return [] }
        return (0..<count).compactMap { index in
            var descriptor: IOUSBConfigurationDescriptorPtr?
            guard device.pointee.pointee.GetConfigurationDescriptorPtr(device, index, &descriptor) == kIOReturnSuccess, let descriptor else { return nil }
            return Data(bytes: descriptor, count: Int(UInt16(littleEndian: descriptor.pointee.wTotalLength)))
        }
    }

    private static func makeDevice(_ service: io_service_t) -> Device? {
        // kIOUSBDeviceUserClientTypeID, kIOUSBDeviceInterfaceID500: macros Swift doesn't get.
        make(service, client: "9DC7B780-9EC0-11D4-A54F-000A27052861", interface: "A33CF047-4B5B-48E2-B57D-0207FCEAE13B")?
            .assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface500>.self)
    }

    private static func makeInterface(_ service: io_service_t) -> Interface? {
        // kIOUSBInterfaceUserClientTypeID, kIOUSBInterfaceInterfaceID500.
        make(service, client: "2D9786C6-9EF3-11D4-AD51-000A27052861", interface: "6C0D38C3-B093-4EA7-809B-09FB5DDDAC16")?
            .assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface500>.self)
    }

    private static func make(_ service: io_service_t, client: String, interface: String) -> UnsafeMutableRawPointer? {
        func uuid(_ text: String) -> CFUUID { CFUUIDCreateFromString(nil, text as CFString) }
        var plugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        // Some devices give "out of resources" the first time.
        for attempt in 0..<5 {
            if attempt > 0 { usleep(2000) }
            let kIOCFPlugInInterfaceID = uuid("C244E858-109C-11D4-91D4-0050E4C6426F")
            if IOCreatePlugInInterfaceForService(service, uuid(client), kIOCFPlugInInterfaceID, &plugIn, &score) == kIOReturnSuccess, plugIn != nil { break }
        }
        guard let plugIn, let calls = plugIn.pointee else { return nil }
        defer { _ = calls.pointee.Release(plugIn) }
        var made: LPVOID?
        guard calls.pointee.QueryInterface(plugIn, CFUUIDGetUUIDBytes(uuid(interface)), &made) == S_OK else { return nil }
        return made
    }

    // MARK: Opening

    func open() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        guard let device = Self.makeDevice(service) else { return false }
        self.device = device
        let result = device.pointee.pointee.USBDeviceOpenSeize(device)
        isOwner = result == kIOReturnSuccess
        guard isOwner || result == kIOReturnExclusiveAccess else {
            close()
            return false
        }
        var source: Unmanaged<CFRunLoopSource>?
        guard device.pointee.pointee.CreateDeviceAsyncEventSource(device, &source) == kIOReturnSuccess, let source else {
            close()
            return false
        }
        self.source = source.takeRetainedValue()
        CFRunLoopAddSource(USBEvents.runLoop, self.source, .commonModes)
        return true
    }

    func configuration() -> Int? {
        guard let device else { return nil }
        // Asking the device itself can lock up a badly made one, so only when macOS doesn't know.
        if let known = Self.activeConfiguration(id) { return known }
        if configurations.count == 1 { return hasInterfaces ? configurations[0].value : nil }
        var value: UInt8 = 0
        guard device.pointee.pointee.GetConfiguration(device, &value) == kIOReturnSuccess, value != 0 else { return nil }
        return Int(value)
    }

    /// The configuration macOS has the device on, from the registry.
    static func activeConfiguration(_ id: UInt64) -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "kUSBCurrentConfiguration" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
        return value == 0 ? nil : value
    }

    func configure(_ value: Int) -> Bool {
        guard let device, isOwner else { return false }
        return device.pointee.pointee.SetConfiguration(device, UInt8(clamping: value)) == kIOReturnSuccess
    }

    // MARK: Interfaces

    private var hasInterfaces: Bool {
        guard let service = service(where: { _ in true }) else { return false }
        IOObjectRelease(service)
        return true
    }

    /// The interface with a number, for the caller to release.
    private func service(where fits: (Int) -> Bool) -> io_service_t? {
        guard let device else { return nil }
        let any = UInt16(kIOUSBFindInterfaceDontCare)
        var request = IOUSBFindInterfaceRequest(bInterfaceClass: any, bInterfaceSubClass: any, bInterfaceProtocol: any, bAlternateSetting: any)
        var iterator: io_iterator_t = 0
        guard device.pointee.pointee.CreateInterfaceIterator(device, &request, &iterator) == kIOReturnSuccess else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            let number = IORegistryEntryCreateCFProperty(service, "bInterfaceNumber" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
            if let number, fits(number) { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    func claim(_ number: Int) -> Bool {
        // Just plugged in or just configured: its interfaces take a moment to appear, and macOS
        // may be looking them over.
        for attempt in 0..<20 {
            if attempt > 0 { usleep(50_000) }
            guard let service = service(where: { $0 == number }) else { continue }
            defer { IOObjectRelease(service) }
            guard let interface = Self.makeInterface(service) else { continue }
            let result = interface.pointee.pointee.USBInterfaceOpen(interface)
            if result == kIOReturnSuccess { return keep(interface, number) }
            _ = interface.pointee.pointee.Release(interface)
            // Another app or a driver of macOS's has it.
            if result != kIOReturnExclusiveAccess || attempt >= 6 { return false }
        }
        return false
    }

    private func keep(_ interface: Interface, _ number: Int) -> Bool {
        var source: Unmanaged<CFRunLoopSource>?
        guard interface.pointee.pointee.CreateInterfaceAsyncEventSource(interface, &source) == kIOReturnSuccess, let source else {
            _ = interface.pointee.pointee.USBInterfaceClose(interface)
            _ = interface.pointee.pointee.Release(interface)
            return false
        }
        let claim = Claimed(interface: interface, source: source.takeRetainedValue())
        CFRunLoopAddSource(USBEvents.runLoop, claim.source, .commonModes)
        claimed[number] = claim
        readPipes(number)
        return true
    }

    private func readPipes(_ number: Int) {
        guard let interface = claimed[number]?.interface else { return }
        var count: UInt8 = 0, setting: UInt8 = 0
        _ = interface.pointee.pointee.GetNumEndpoints(interface, &count)
        _ = interface.pointee.pointee.GetAlternateSetting(interface, &setting)
        // For the pipes macOS won't describe, by their order in the descriptor.
        let listed = configurations.first { $0.value == configuration() }?.interfaces.first { $0.number == number }?
            .alternates.first { $0.setting == Int(setting) }?.endpoints ?? []
        claimed[number]?.pipes = (0..<Int(count)).map { index in
            var direction: UInt8 = 0, endpoint: UInt8 = 0, type: UInt8 = 0, size: UInt16 = 0, interval: UInt8 = 0
            let result = interface.pointee.pointee.GetPipeProperties(interface, UInt8(index + 1), &direction, &endpoint, &type, &size, &interval)
            if result == kIOReturnSuccess { return (Int(direction) == kUSBIn ? 0x80 : 0) | (endpoint & 0x0F) }
            return listed.indices.contains(index) ? listed[index].address : 0
        }
    }

    func release(_ number: Int) {
        guard let claim = claimed.removeValue(forKey: number) else { return }
        let interface = claim.interface
        for pipe in 0...claim.pipes.count { _ = interface.pointee.pointee.AbortPipe(interface, UInt8(pipe)) }
        // Each transfer hears how it ended before what would tell it goes away.
        _ = claim.underWay.wait(timeout: .now() + 2)
        CFRunLoopRemoveSource(USBEvents.runLoop, claim.source, .commonModes)
        _ = interface.pointee.pointee.USBInterfaceClose(interface)
        _ = interface.pointee.pointee.Release(interface)
    }

    func select(_ number: Int, alternate: Int) -> Bool {
        guard let claim = claimed[number] else { return false }
        let interface = claim.interface
        let result = interface.pointee.pointee.SetAlternateInterface(interface, UInt8(clamping: alternate))
        if result == Self.stalled {
            // A device with only one setting may refuse to be told to use it (USB 2.0, 9.4.10).
            var current: UInt8 = 0
            guard interface.pointee.pointee.GetAlternateSetting(interface, &current) == kIOReturnSuccess, Int(current) == alternate else { return false }
            for pipe in claim.pipes.indices { _ = interface.pointee.pointee.ClearPipeStallBothEnds(interface, UInt8(pipe + 1)) }
            return true
        }
        guard result == kIOReturnSuccess else { return false }
        readPipes(number)
        return true
    }

    private func pipe(_ endpoint: UInt8) -> (claim: Claimed, number: UInt8)? {
        for claim in claimed.values {
            if let index = claim.pipes.firstIndex(of: endpoint) { return (claim, UInt8(index + 1)) }
        }
        return nil
    }

    func clearHalt(_ endpoint: UInt8) -> Bool {
        guard let (claim, pipe) = pipe(endpoint) else { return false }
        return claim.interface.pointee.pointee.ClearPipeStallBothEnds(claim.interface, pipe) == kIOReturnSuccess
    }

    // MARK: Transfers

    /// One transfer: its memory stays put until macOS has said how it went.
    private final class Transfer {
        let bytes: UnsafeMutableRawPointer
        let request = UnsafeMutablePointer<IOUSBDevRequestTO>.allocate(capacity: 1)
        let size: Int
        private let incoming: Bool
        private let group: DispatchGroup
        private let done: (USBOutcome) -> Void

        init(data: Data, length: Int?, group: DispatchGroup, done: @escaping (USBOutcome) -> Void) {
            incoming = length != nil
            size = length ?? data.count
            bytes = .allocate(byteCount: max(size, 1), alignment: 16)
            if incoming { memset(bytes, 0, max(size, 1)) } else { data.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: size)) }
            (self.group, self.done) = (group, done)
        }

        deinit {
            bytes.deallocate()
            request.deallocate()
        }

        /// Starts it with one of IOUSBLib's calls, which takes a function and what to give it.
        func start(_ call: (IOAsyncCallback1, UnsafeMutableRawPointer) -> IOReturn) {
            group.enter()
            let me = Unmanaged.passRetained(self)
            let result = call({ me, result, count in
                guard let me else { return }
                Unmanaged<Transfer>.fromOpaque(me).takeRetainedValue().finish(result, count: Int(bitPattern: count))
            }, me.toOpaque())
            guard result != kIOReturnSuccess else { return }
            me.release()
            finish(result, count: 0)
        }

        private func finish(_ result: IOReturn, count: Int) {
            let count = min(max(count, 0), size)
            done(USBOutcome(status: USBDeviceIO.status(result), data: incoming ? Data(bytes: bytes, count: count) : Data(), count: count))
            group.leave()
        }
    }

    func transfer(_ endpoint: UInt8, data: Data, length: Int, done: @escaping (USBOutcome) -> Void) {
        guard let (claim, pipe) = pipe(endpoint) else { return done(USBOutcome(status: .failed)) }
        let interface = claim.interface, calls = interface.pointee.pointee, incoming = endpoint & 0x80 != 0
        let transfer = Transfer(data: data, length: incoming ? length : nil, group: claim.underWay, done: done)
        transfer.start { callback, me in
            incoming
                ? calls.ReadPipeAsync(interface, pipe, transfer.bytes, UInt32(transfer.size), callback, me)
                : calls.WritePipeAsync(interface, pipe, transfer.bytes, UInt32(transfer.size), callback, me)
        }
    }

    func control(_ setup: USBSetup, data: Data, length: Int?, done: @escaping (USBOutcome) -> Void) {
        guard let device else { return done(USBOutcome(status: .disconnected)) }
        // A device macOS wouldn't hand over still answers through an interface that was claimed.
        let through = isOwner ? nil : claimed.values.first
        let transfer = Transfer(data: data, length: length, group: through?.underWay ?? underWay, done: done)
        transfer.request.initialize(to: IOUSBDevRequestTO(
            bmRequestType: setup.requestType(incoming: length != nil), bRequest: setup.request, wValue: setup.value, wIndex: setup.index,
            wLength: UInt16(clamping: transfer.size), pData: transfer.bytes, wLenDone: 0, noDataTimeout: 0, completionTimeout: 0
        ))
        transfer.start { callback, me in
            if let interface = through?.interface {
                interface.pointee.pointee.ControlRequestAsyncTO(interface, 0, transfer.request, callback, me)
            } else {
                device.pointee.pointee.DeviceRequestAsyncTO(device, transfer.request, callback, me)
            }
        }
    }

    /// kIOUSBPipeStalled, a macro Swift doesn't get.
    private static let stalled = IOReturn(bitPattern: 0xE000_404F)

    private static func status(_ result: IOReturn) -> USBOutcome.Status {
        switch result {
        case kIOReturnSuccess, kIOReturnUnderrun: .ok
        case stalled: .stall
        case kIOReturnOverrun: .babble
        case kIOReturnAborted: .cancelled
        case kIOReturnNoDevice, kIOReturnNotAttached, kIOReturnOffline: .disconnected
        default: .failed
        }
    }

    // MARK: Closing

    func close() {
        claimed.keys.forEach(release)
        guard let device else { return }
        self.device = nil
        _ = device.pointee.pointee.USBDeviceAbortPipeZero(device)
        _ = underWay.wait(timeout: .now() + 2)
        if let source { CFRunLoopRemoveSource(USBEvents.runLoop, source, .commonModes) }
        source = nil
        if isOwner { _ = device.pointee.pointee.USBDeviceClose(device) }
        isOwner = false
        _ = device.pointee.pointee.Release(device)
    }
}

/// The thread macOS reports finished transfers on, started with the first device opened.
private enum USBEvents {
    static let runLoop: CFRunLoop = {
        let started = DispatchSemaphore(value: 0)
        var loop: CFRunLoop!
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // Something to wait for, or the loop would end at once.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            started.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "Tuff.USB.events"
        thread.qualityOfService = .userInitiated
        thread.start()
        started.wait()
        return loop
    }()
}
