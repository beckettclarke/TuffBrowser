import Foundation
import IOKit
import IOKit.hid
import IOKit.serial

/// Which of the three APIs a device is reached through.
enum DeviceKind: String, Codable, CaseIterable {
    case serial, hid, usb

    var symbol: String { self == .hid ? "keyboard" : "cable.connector" }
}

/// A serial port, one interface of a HID device or a whole USB device, plugged in or paired now.
struct AttachedDevice: Identifiable {
    /// macOS's ID for this connection: another one after unplugging and plugging back in.
    let id: UInt64
    let kind: DeviceKind
    /// The same for everything on one physical device (a keyboard's interfaces, a debugger's two
    /// ports).
    let physicalID: UInt64
    let vendorID: Int?
    let productID: Int?
    let serialNumber: String?
    let name: String
    /// Serial: `/dev/cu.…`.
    var path = ""
    /// Serial: distinguishes ports on a multi-port USB adapter (e.g. `bInterfaceNumber`).
    var portID: String?
    /// Serial, over Bluetooth: which service of which device.
    var bluetooth: BluetoothPort?
    /// HID: what pages may see and use.
    var access: HIDAccess?
    var usb: USBDescription?
    /// USB: which socket it is in, through any hubs.
    var location: Int?
    /// USB: what plays the device's part, for tests; nil for a real one.
    var pretend: USBHardware?

    /// USB: the way to the device itself.
    var hardware: USBHardware { pretend ?? USBDeviceIO(id: id, configurations: usb?.configurations ?? []) }
}

/// The serial ports, HID devices and USB devices of this Mac, kept up to date while a page is using
/// one of the APIs (`watch`). Main thread only.
final class DeviceRegistry {
    static let shared = DeviceRegistry()

    /// Told of each device that comes or goes.
    var onChange: ((_ device: AttachedDevice, _ attached: Bool) -> Void)?
    /// Told, before anyone waiting for it, that a USB device is back from a reset under another ID.
    var onReturn: ((_ old: AttachedDevice, _ new: AttachedDevice) -> Void)?
    private struct Return { let token = UUID(); let device: AttachedDevice; var isGone = false; let done: (AttachedDevice?) -> Void }
    private var returning: [UInt64: Return] = [:]
    private var devices: [DeviceKind: [UInt64: AttachedDevice]] = [:]
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var usesBluetooth = false
    /// Stand-ins for hardware, for tests.
    private var standIns: [AttachedDevice] = []

    /// Devices of a kind, sorted by name. The first call starts watching that kind.
    func attached(_ kind: DeviceKind) -> [AttachedDevice] {
        watch(kind)
        return (devices[kind] ?? [:]).values.sorted { ($0.name, $0.path, $0.id) < ($1.name, $1.path, $1.id) }
    }

    func device(_ id: UInt64, kind: DeviceKind) -> AttachedDevice? { devices[kind]?[id] }

    private func watch(_ kind: DeviceKind) {
        guard devices[kind] == nil else { return }
        devices[kind] = [:]
        if port == nil {
            port = IONotificationPortCreate(kIOMainPortDefault)
            IONotificationPortSetDispatchQueue(port, .main)
            #if DEBUG
            standIns.append(contentsOf: Self.standInsFromEnvironment())
            #endif
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let callback: IOServiceMatchingCallback = { context, iterator in
                guard let context else { return }
                DeviceRegistry.drain(iterator)
                Unmanaged<DeviceRegistry>.fromOpaque(context).takeUnretainedValue().refreshAll()
            }
            guard IOServiceAddMatchingNotification(port, type, Self.matching(kind), callback, context, &iterator) == KERN_SUCCESS else { continue }
            // Notifications only start once the iterator has been emptied.
            Self.drain(iterator)
            iterators.append(iterator)
        }
        refresh(kind, announce: false)
    }

    private func refreshAll() {
        for kind in DeviceKind.allCases where devices[kind] != nil { refresh(kind, announce: true) }
    }

    private func refresh(_ kind: DeviceKind, announce: Bool) {
        let known = devices[kind] ?? [:]
        var now: [UInt64: AttachedDevice] = [:]
        for device in standIns where device.kind == kind { now[device.id] = device }
        var iterator: io_iterator_t = 0
        if !(kind == .usb && Self.isPretending), IOServiceGetMatchingServices(kIOMainPortDefault, Self.matching(kind), &iterator) == KERN_SUCCESS {
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard let id = Self.entryID(service) else { continue }
                if let device = known[id] ?? Self.read(service, kind, id: id) {
                    now[id] = device
                }
            }
            IOObjectRelease(iterator)
        }
        if kind == .serial, usesBluetooth {
            for port in BluetoothPorts.shared.attached() { now[port.id] = port }
        }
        devices[kind] = now
        guard announce else { return }
        for (id, device) in known where now[id] == nil {
            if returning[id] != nil { returning[id]?.isGone = true } else { onChange?(device, false) }
        }
        for (id, device) in now {
            // A paired device is there whether it is connected or not, and pages hear of it connecting.
            if let port = device.bluetooth {
                if port.isConnected != known[id]?.bluetooth?.isConnected ?? false { onChange?(device, port.isConnected) }
                continue
            }
            guard known[id] == nil else { continue }
            if let back = returning.first(where: { $0.value.isGone && Self.isSame($0.value.device, device) }) {
                returning[back.key] = nil
                onReturn?(back.value.device, device)
                back.value.done(device)
            } else {
                onChange?(device, true)
            }
        }
    }

    /// Counts the serial ports of paired Bluetooth devices in from now on.
    func lookForBluetoothPorts() {
        watch(.serial)
        BluetoothPorts.source.onChange = { [weak self] in self?.refresh(.serial, announce: true) }
        let known = usesBluetooth
        usesBluetooth = true
        refresh(.serial, announce: known)
    }

    private static func isSame(_ one: AttachedDevice, _ other: AttachedDevice) -> Bool {
        one.kind == other.kind && one.vendorID == other.vendorID && one.productID == other.productID
            && one.serialNumber == other.serialNumber && one.location == other.location
    }

    /// Keeps quiet about a USB device leaving and coming back, as it does when it is reset. `done`
    /// gets it as it came back, or nil if it hasn't in 5 seconds.
    @discardableResult
    func expectReturn(of device: AttachedDevice, done: @escaping (AttachedDevice?) -> Void) -> UUID {
        let entry = Return(device: device, done: done)
        returning[device.id] = entry
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [self] in stopExpecting(device, token: entry.token) }
        return entry.token
    }

    func stopExpecting(_ device: AttachedDevice, token: UUID? = nil) {
        if let token, returning[device.id]?.token != token { return }
        guard let late = returning.removeValue(forKey: device.id) else { return }
        if late.isGone { onChange?(device, false) }
        late.done(nil)
    }

    // MARK: Stand-ins

    func addStandIn(_ device: AttachedDevice) {
        standIns.append(device)
        refreshAll()
    }

    func removeStandIn(_ id: UInt64) {
        standIns.removeAll { $0.id == id }
        refreshAll()
    }

    #if DEBUG
    /// While trying things on a `PretendPhone`, real USB devices are left alone: one may be in the
    /// middle of something.
    private static let isPretending = ProcessInfo.processInfo.environment["TUFF_USB_TEST_PHONE"] != nil || hostingTests
    #else
    private static let isPretending = false
    #endif

    #if DEBUG
    /// `TUFF_SERIAL_TEST_PORT=<path>|<vendor>|<product>|<name>`: a terminal device to show as a
    /// serial port, so a script can play the part of the hardware. `TUFF_USB_TEST_PHONE=1`: a
    /// `PretendPhone` on USB.
    private static func standInsFromEnvironment() -> [AttachedDevice] {
        let environment = ProcessInfo.processInfo.environment
        var devices = environment["TUFF_USB_TEST_PHONE"] == nil ? [] : [PretendPhone().device(id: 2)]
        let parts = (environment["TUFF_SERIAL_TEST_PORT"] ?? "").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 4 {
            devices.append(AttachedDevice(
                id: 1, kind: .serial, physicalID: 1, vendorID: Int(parts[1]), productID: Int(parts[2]),
                serialNumber: "test", name: parts[3], path: parts[0]
            ))
        }
        return devices
    }
    #endif

    // MARK: Reading the registry

    private static func matching(_ kind: DeviceKind) -> CFDictionary {
        switch kind {
        case .serial: IOServiceMatching(kIOSerialBSDServiceValue)
        case .hid: IOServiceMatching(kIOHIDDeviceKey)
        case .usb: IOServiceMatching("IOUSBHostDevice")
        }
    }

    private static func read(_ service: io_registry_entry_t, _ kind: DeviceKind, id: UInt64) -> AttachedDevice? {
        switch kind {
        case .serial: serialPort(service, id: id)
        case .hid: hidDevice(service, id: id)
        case .usb: usbDevice(service, id: id)
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    private static func entryID(_ service: io_registry_entry_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : nil
    }

    private static func property(_ service: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// The nearest ancestor conforming to `className` (caller must `IOObjectRelease`), or nil.
    private static func ancestor(_ service: io_registry_entry_t, conformingTo className: String) -> io_registry_entry_t? {
        var entry = service
        IOObjectRetain(entry)
        for _ in 0..<24 {
            if IOObjectConformsTo(entry, className) != 0 { return entry }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else {
                IOObjectRelease(entry)
                return nil
            }
            IOObjectRelease(entry)
            entry = parent
        }
        IOObjectRelease(entry)
        return nil
    }

    /// The USB device a service belongs to, or a stable Bluetooth group ID, or `fallback`.
    private static func physicalID(_ service: io_registry_entry_t, fallback: UInt64) -> UInt64 {
        if let usb = ancestor(service, conformingTo: "IOUSBHostDevice") {
            defer { IOObjectRelease(usb) }
            return entryID(usb) ?? fallback
        }
        if let unique = text(property(service, kIOHIDPhysicalDeviceUniqueIDKey))
            ?? text(property(service, "DeviceAddress")) {
            // Stable FNV-1a 64-bit hash so all interfaces of a Bluetooth HID device share one physicalID.
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325
            for byte in unique.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x0000_0100_0000_01b3
            }
            // Keep out of macOS's registry entry IDs (low 62 bits) and BluetoothPorts's (bit 63).
            return (hash & 0x3FFF_FFFF_FFFF_FFFF) | (1 << 62)
        }
        return fallback
    }

    private static func text(_ value: Any?) -> String? {
        (value as? String).map(\.trimmed).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Ports macOS always has, with nothing at the other end.
    private static let hiddenPorts = ["/dev/cu.Bluetooth-Incoming-Port", "/dev/cu.debug-console", "/dev/cu.wlan-debug"]

    private static func serialPort(_ service: io_registry_entry_t, id: UInt64) -> AttachedDevice? {
        guard let path = property(service, kIOCalloutDeviceKey) as? String, !hiddenPorts.contains(path) else { return nil }
        // Read USB properties only from the device's own `IOUSBHostDevice`, never from parent USB hubs/docks.
        let usb = ancestor(service, conformingTo: "IOUSBHostDevice")
        defer { if let usb { IOObjectRelease(usb) } }
        let vendor = usb.flatMap { property($0, "idVendor") as? Int }
        let product = vendor == nil ? nil : usb.flatMap { property($0, "idProduct") as? Int }
        let serial = vendor == nil ? nil : usb.flatMap { text(property($0, "USB Serial Number")) }
        let usbName = vendor == nil ? nil : usb.flatMap { text(property($0, "USB Product Name")) }
        let fallbackName = path.hasPrefix("/dev/cu.") ? String(path.dropFirst("/dev/cu.".count)) : path
        let iface = ancestor(service, conformingTo: "IOUSBHostInterface")
        defer { if let iface { IOObjectRelease(iface) } }
        let portID = iface.flatMap { property($0, "bInterfaceNumber") as? Int }.map { "if\($0)" }
            ?? text(property(service, kIOTTYSuffixKey))
        return AttachedDevice(
            id: id, kind: .serial, physicalID: usb.flatMap(entryID) ?? id,
            vendorID: vendor, productID: product, serialNumber: serial,
            name: usbName ?? fallbackName, path: path, portID: portID
        )
    }

    private static func hidDevice(_ service: io_registry_entry_t, id: UInt64) -> AttachedDevice? {
        // The Mac's own sensors, keyboard and trackpad are HID devices too, and so are the
        // private channels to AirPods. Pages only get what the user connected.
        guard let transport = property(service, kIOHIDTransportKey) as? String,
              transport == kIOHIDTransportUSBValue || transport.hasPrefix("Bluetooth"),
              (property(service, "Built-In") as? NSNumber)?.boolValue != true,
              let descriptor = property(service, kIOHIDReportDescriptorKey) as? Data,
              let vendor = property(service, kIOHIDVendorIDKey) as? Int,
              let product = property(service, kIOHIDProductIDKey) as? Int else { return nil }
        let access = HIDAccess(vendorID: vendor, productID: product, collections: HIDReportDescriptor.parse(descriptor))
        // Nothing but a keyboard or a mouse: not a page's business.
        guard !access.collections.isEmpty else { return nil }
        return AttachedDevice(
            id: id, kind: .hid, physicalID: physicalID(service, fallback: id), vendorID: vendor, productID: product,
            serialNumber: text(property(service, kIOHIDSerialNumberKey)),
            name: text(property(service, kIOHIDProductKey)) ?? "Unnamed device",
            access: access
        )
    }

    private static func usbDevice(_ service: io_registry_entry_t, id: UInt64) -> AttachedDevice? {
        func number(_ key: String) -> Int? { property(service, key) as? Int }
        let hub = 9
        guard let vendor = number("idVendor"), let product = number("idProduct"), number("bDeviceClass") != hub,
              (property(service, "Built-In") as? NSNumber)?.boolValue != true,
              !USBDescription.isBlocked(vendorID: vendor, productID: product) else { return nil }
        let names = interfaceNames(service)
        let maker = text(property(service, "USB Vendor Name"))
        let usb = USBDescription(
            manufacturer: maker, usbVersion: number("bcdUSB") ?? 0x0200, deviceVersion: number("bcdDevice") ?? 0,
            classCode: number("bDeviceClass") ?? 0, subclassCode: number("bDeviceSubClass") ?? 0, protocolCode: number("bDeviceProtocol") ?? 0,
            configurations: USBDeviceIO.configurations(of: service).compactMap { USBConfiguration.parse($0, names: names) },
            activeConfiguration: USBDeviceIO.activeConfiguration(id)
        )
        guard usb.isUsable else { return nil }
        return AttachedDevice(
            id: id, kind: .usb, physicalID: id, vendorID: vendor, productID: product,
            serialNumber: text(property(service, "USB Serial Number")),
            name: text(property(service, "USB Product Name")) ?? maker.map { "\($0) device" } ?? String(format: "Unnamed device (%04x:%04x)", vendor, product),
            usb: usb, location: number("locationID")
        )
    }

    /// What a USB device calls its interfaces, by number, for those macOS has asked.
    private static func interfaceNames(_ service: io_registry_entry_t) -> [Int: String] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }
        var names: [Int: String] = [:]
        while case let child = IOIteratorNext(iterator), child != 0 {
            if let number = property(child, "bInterfaceNumber") as? Int, let name = text(property(child, "kUSBString")) { names[number] = name }
            IOObjectRelease(child)
        }
        return names
    }
}
