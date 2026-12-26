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
    var canConfigure: Bool { isOwner }
    private var claimed: [Int: Claimed] = [:]
    /// The bus frame each isochronous endpoint's next transfer starts at, so they follow on.
    private var nextFrame: [UInt8: UInt64] = [:]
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

    func text(_ index: UInt8) -> String? {
        guard let device else { return nil }
        // In the first language the device has.
        guard let languages = descriptor(device, 3 << 8, 0), languages.count >= 4 else { return nil }
        let language = UInt16(languages[2]) | UInt16(languages[3]) << 8
        guard let text = descriptor(device, 3 << 8 | UInt16(index), language), text.count > 2, text[1] == 3 else { return nil }
        return String(data: Data(text[2..<max(2, min(text.count, Int(text[0])))]), encoding: .utf16LittleEndian).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Asks the device for a descriptor, for at most a tenth of a second.
    private func descriptor(_ device: Device, _ value: UInt16, _ index: UInt16) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 255), read = 0
        let result = bytes.withUnsafeMutableBytes { raw -> IOReturn in
            var request = IOUSBDevRequestTO(
                bmRequestType: 0x80, bRequest: 6, wValue: value, wIndex: index, wLength: UInt16(raw.count), pData: raw.baseAddress,
                wLenDone: 0, noDataTimeout: 20, completionTimeout: 100
            )
            defer { read = Int(request.wLenDone) }
            return device.pointee.pointee.DeviceRequestTO(device, &request)
        }
        return (result == kIOReturnSuccess || result == kIOReturnUnderrun) ? Array(bytes.prefix(read)) : nil
    }

    func reset() -> Bool {
        // ResetDevice has done nothing since OS X 10.11.
        guard let device, isOwner, device.pointee.pointee.USBDeviceReEnumerate(device, 0) == kIOReturnSuccess else { return false }
        close()
        return true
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
        for endpoint in claim.pipes { nextFrame[endpoint] = nil }
        let interface = claim.interface
        for pipe in 0...claim.pipes.count { _ = interface.pointee.pointee.AbortPipe(interface, UInt8(pipe)) }
        // Each transfer hears how it ended before what would tell it goes away.
        _ = claim.underWay.wait(timeout: .now() + 2)
        // Per WebUSB, releasing an interface resets its alternate setting back to 0 so a later
        // claim starts with alternate 0 active in both macOS and JS.
        var setting: UInt8 = 0
        if interface.pointee.pointee.GetAlternateSetting(interface, &setting) == kIOReturnSuccess, setting != 0 {
            _ = interface.pointee.pointee.SetAlternateInterface(interface, 0)
        }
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
        for endpoint in claim.pipes { nextFrame[endpoint] = nil }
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
        /// An isochronous transfer's packets.
        let frames: UnsafeMutableBufferPointer<IOUSBIsocFrame>
        private let incoming: Bool
        private let group: DispatchGroup
        private let done: (USBOutcome) -> Void

        init(data: Data, length: Int?, packets: [Int] = [], group: DispatchGroup, done: @escaping (USBOutcome) -> Void) {
            incoming = length != nil
            size = max(length ?? data.count, 0)
            bytes = .allocate(byteCount: max(size, 1), alignment: 16)
            if incoming { memset(bytes, 0, max(size, 1)) } else { data.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: size)) }
            frames = .allocate(capacity: packets.count)
            _ = frames.initialize(from: packets.map { IOUSBIsocFrame(frStatus: kIOReturnSuccess, frReqCount: UInt16(clamping: $0), frActCount: 0) })
            (self.group, self.done) = (group, done)
        }

        deinit {
            bytes.deallocate()
            request.deallocate()
            frames.deallocate()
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
            // Isochronous: every packet's place in the memory is as it was asked for.
            let count = frames.isEmpty ? min(max(count, 0), size) : size
            done(USBOutcome(
                status: USBDeviceIO.status(result), data: incoming ? Data(bytes: bytes, count: count) : Data(), count: count,
                packets: frames.map { (USBDeviceIO.status($0.frStatus), min(Int($0.frActCount), Int($0.frReqCount))) }
            ))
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

    func isochronous(_ endpoint: USBEndpoint, data: Data, lengths: [Int], done: @escaping (USBOutcome) -> Void) {
        guard let device, let (claim, pipe) = pipe(endpoint.address) else { return done(USBOutcome(status: .failed)) }
        let interface = claim.interface, calls = interface.pointee.pointee, incoming = endpoint.address & 0x80 != 0
        var frame: UInt64 = 0, time: UInt64 = 0, speed: UInt8 = 0
        // The time's own type, AbsoluteTime, has no name in Swift.
        let isKnown = withUnsafeMutablePointer(to: &time) {
            calls.GetBusFrameNumber(interface, &frame, UnsafeMutablePointer(OpaquePointer($0))) == kIOReturnSuccess
        }
        guard isKnown else { return done(USBOutcome(status: .failed)) }
        _ = device.pointee.pointee.GetDeviceSpeed(device, &speed)
        // A little ahead, or straight after the one before. A turn comes every 2^(interval - 1)
        // frames, or eighths of a frame from high speed up (round up so trailing microframes don't overlap).
        frame = max(frame + 4, nextFrame[endpoint.address] ?? 0)
        let turns = UInt64(lengths.count) << UInt64(min(max(endpoint.interval, 1), 16) - 1)
        nextFrame[endpoint.address] = frame + (Int(speed) <= kUSBDeviceSpeedFull ? turns : (turns + 7) / 8)
        let transfer = Transfer(data: data, length: incoming ? lengths.reduce(0, +) : nil, packets: lengths, group: claim.underWay, done: done)
        let frames = transfer.frames.baseAddress, count = UInt32(lengths.count)
        transfer.start { callback, me in
            incoming
                ? calls.ReadIsochPipeAsync(interface, pipe, transfer.bytes, frame, count, frames, callback, me)
                : calls.WriteIsochPipeAsync(interface, pipe, transfer.bytes, frame, count, frames, callback, me)
        }
    }

    func control(_ setup: USBSetup, data: Data, length: Int?, done: @escaping (USBOutcome) -> Void) {
        guard let device else { return done(USBOutcome(status: .disconnected)) }
        // A device macOS wouldn't hand over still answers through a claimed interface; prefer the
        // targeted interface/endpoint's claim so releasing an unrelated interface won't abort it.
        let through: Claimed?
        if isOwner {
            through = nil
        } else {
            switch setup.recipient {
            case .interface: through = claimed[Int(setup.index & 0xFF)] ?? claimed.values.first
            case .endpoint: through = pipe(UInt8(setup.index & 0x8F))?.claim ?? claimed.values.first
            case .device, .other: through = claimed.values.first
            }
        }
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
        nextFrame = [:]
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
