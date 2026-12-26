import Foundation
import IOKit
import IOKit.hid
import IOKit.serial

/// Which of the two APIs a device is reached through.
enum DeviceKind: String, Codable, CaseIterable { case serial, hid }

/// A serial port, or one interface of a HID device, plugged in or paired now.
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
    /// HID: what pages may see and use.
    var access: HIDAccess?
}

/// The serial ports and HID devices of this Mac, kept up to date while a page is using either API
/// (`watch`). Main thread only.
final class DeviceRegistry {
    static let shared = DeviceRegistry()

    /// Told of each device that comes or goes.
    var onChange: ((_ device: AttachedDevice, _ attached: Bool) -> Void)?
    private var devices: [DeviceKind: [UInt64: AttachedDevice]] = [:]
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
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
        if IOServiceGetMatchingServices(kIOMainPortDefault, Self.matching(kind), &iterator) == KERN_SUCCESS {
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard let id = Self.entryID(service) else { continue }
                if let device = known[id] ?? (kind == .serial ? Self.serialPort(service, id: id) : Self.hidDevice(service, id: id)) {
                    now[id] = device
                }
            }
            IOObjectRelease(iterator)
        }
        devices[kind] = now
        guard announce else { return }
        for (id, device) in known where now[id] == nil { onChange?(device, false) }
        for (id, device) in now where known[id] == nil { onChange?(device, true) }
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
    /// `TUFF_SERIAL_TEST_PORT=<path>|<vendor>|<product>|<name>`: a terminal device to show as a
    /// serial port, so a script can play the part of the hardware.
    private static func standInsFromEnvironment() -> [AttachedDevice] {
        guard let value = ProcessInfo.processInfo.environment["TUFF_SERIAL_TEST_PORT"] else { return [] }
        let parts = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 else { return [] }
        return [AttachedDevice(
            id: 1, kind: .serial, physicalID: 1, vendorID: Int(parts[1]), productID: Int(parts[2]),
            serialNumber: "test", name: parts[3], path: parts[0]
        )]
    }
    #endif

    // MARK: Reading the registry

    private static func matching(_ kind: DeviceKind) -> CFDictionary {
        IOServiceMatching(kind == .serial ? kIOSerialBSDServiceValue : kIOHIDDeviceKey)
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

    /// The property on the service or whatever it hangs off (the USB device).
    private static func inherited(_ service: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        )
    }

    /// The USB device a service belongs to, or itself when it isn't on USB.
    private static func physicalID(_ service: io_registry_entry_t, fallback: UInt64) -> UInt64 {
        var entry = service
        IOObjectRetain(entry)
        defer { IOObjectRelease(entry) }
        for _ in 0..<24 {
            if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 { return entryID(entry) ?? fallback }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { return fallback }
            IOObjectRelease(entry)
            entry = parent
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
        let vendor = inherited(service, "idVendor") as? Int
        return AttachedDevice(
            id: id, kind: .serial, physicalID: physicalID(service, fallback: id),
            vendorID: vendor, productID: vendor == nil ? nil : inherited(service, "idProduct") as? Int,
            serialNumber: vendor == nil ? nil : text(inherited(service, "USB Serial Number")),
            name: (vendor == nil ? nil : text(inherited(service, "USB Product Name")))
                ?? String(path.dropFirst("/dev/cu.".count)),
            path: path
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
}
