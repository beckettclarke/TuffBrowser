import Foundation

/// What a USB device says about itself, as WebUSB shows it to a page.
struct USBDescription {
    var manufacturer: String?
    /// Binary-coded decimal: 0x0210 is 2.1.
    var usbVersion = 0x0200
    var deviceVersion = 0
    var classCode = 0
    var subclassCode = 0
    var protocolCode = 0
    var configurations: [USBConfiguration] = []
    /// The value of the configuration in use when the device was listed; nil when it has none yet.
    var activeConfiguration: Int?

    /// Something a page could claim. A plain keyboard or a memory stick has nothing.
    var isUsable: Bool { configurations.contains { $0.interfaces.contains { !$0.isProtected } } }

    /// Security keys, whatever they say they are: WebUSB's blocklist
    /// (github.com/WICG/webusb/blob/main/blocklist.txt, with Chromium's additions).
    static func isBlocked(vendorID: Int, productID: Int) -> Bool { blocked[vendorID]?.contains(productID) ?? false }

    private static let blocked: [Int: Set<Int>] = [
        0x096E: [0x0850, 0x0852, 0x0853, 0x0854, 0x0856, 0x0858, 0x085A, 0x085B, 0x0880],
        0x09C3: [0x0023],
        0x1050: [
            0x0010, 0x0018, 0x0030, 0x0110, 0x0111, 0x0112, 0x0113, 0x0114, 0x0115, 0x0116, 0x0120, 0x0200, 0x0211,
            0x0401, 0x0402, 0x0403, 0x0404, 0x0405, 0x0406, 0x0407, 0x0410,
        ],
        0x10C4: [0x8ACF], 0x1209: [0xF1D2], 0x18D1: [0x5026], 0x1A44: [0x00BB], 0x1D50: [0x60FC], 0x1E0D: [0xF1AE, 0xF1D0],
        0x1EA8: [0xF025], 0x20A0: [0x4287], 0x24DC: [0x0101], 0x2581: [0xF1D0], 0x2ABE: [0x1002], 0x2CCF: [0x0880],
    ]

    var forPage: [String: Any] {
        var info: [String: Any] = [
            "usbVersion": usbVersion, "deviceVersion": deviceVersion,
            "deviceClass": classCode, "deviceSubclass": subclassCode, "deviceProtocol": protocolCode,
            "configurations": configurations.map(\.forPage),
        ]
        info["manufacturerName"] = manufacturer
        info["active"] = activeConfiguration
        return info
    }
}

struct USBConfiguration {
    let value: Int
    /// Which of the device's texts is its name; 0 for none.
    var nameIndex: UInt8 = 0
    var interfaces: [USBInterface] = []

    var forPage: [String: Any] { ["value": value, "interfaces": interfaces.map(\.forPage)] }

    /// Reads a configuration descriptor (USB 2.0, 9.6.3) with everything in it. A device can send
    /// anything: what doesn't add up is left out. `names` are the interfaces' own.
    static func parse(_ data: Data, names: [Int: String] = [:]) -> USBConfiguration? {
        let bytes = [UInt8](data)
        guard bytes.count >= 9, bytes[0] >= 9, bytes[1] == 2 else { return nil }
        var configuration = USBConfiguration(value: Int(bytes[5]), nameIndex: bytes[6])
        // Where the endpoints that follow belong.
        var current: (interface: Int, alternate: Int)?
        var at = Int(bytes[0])
        while at + 2 <= bytes.count {
            let length = Int(bytes[at]), type = bytes[at + 1]
            guard length >= 2, at + length <= bytes.count else { break }
            let part = Array(bytes[at..<(at + length)])
            at += length
            switch type {
            case 4 where length >= 9:
                let number = Int(part[2]), setting = Int(part[3]), nameIndex = part[8]
                let alternate = USBAlternate(
                    setting: setting, classCode: Int(part[5]), subclassCode: Int(part[6]), protocolCode: Int(part[7]),
                    nameIndex: nameIndex, name: nameIndex != 0 && setting == 0 ? names[number] : nil
                )
                let index = configuration.interfaces.firstIndex { $0.number == number } ?? configuration.interfaces.count
                if index == configuration.interfaces.count { configuration.interfaces.append(USBInterface(number: number)) }
                guard !configuration.interfaces[index].alternates.contains(where: { $0.setting == setting }) else {
                    current = nil
                    continue
                }
                configuration.interfaces[index].alternates.append(alternate)
                current = (index, configuration.interfaces[index].alternates.count - 1)
            case 5 where length >= 7:
                guard let current, let kind = USBEndpoint.Kind(rawValue: part[3] & 3), part[2] & 0x0F != 0 else { continue }
                configuration.interfaces[current.interface].alternates[current.alternate].endpoints.append(USBEndpoint(
                    address: part[2] & 0x8F, kind: kind, packetSize: (Int(part[4]) | Int(part[5]) << 8) & 0x7FF, interval: Int(part[6])
                ))
            default: continue
            }
        }
        return configuration
    }
}

struct USBInterface {
    let number: Int
    var alternates: [USBAlternate] = []

    /// Audio, HID, storage, smart cards, video, audio and video, wireless controllers: classes
    /// macOS and other APIs look after, which WebUSB keeps from pages.
    private static let protected: Set<Int> = [0x01, 0x03, 0x08, 0x0B, 0x0E, 0x10, 0xE0]

    var isProtected: Bool { alternates.contains { Self.protected.contains($0.classCode) } }
    var forPage: [String: Any] { ["number": number, "alternates": alternates.map(\.forPage)] }
}

struct USBAlternate {
    let setting: Int
    let classCode: Int
    let subclassCode: Int
    let protocolCode: Int
    var nameIndex: UInt8 = 0
    var name: String?
    var endpoints: [USBEndpoint] = []

    var forPage: [String: Any] {
        var info: [String: Any] = [
            "setting": setting, "class": classCode, "subclass": subclassCode, "protocol": protocolCode, "endpoints": endpoints.map(\.forPage),
        ]
        info["name"] = name
        return info
    }
}

struct USBEndpoint {
    enum Kind: UInt8 { case isochronous = 1, bulk, interrupt }

    /// Its number, with 0x80 for the ones that send to the Mac.
    let address: UInt8
    let kind: Kind
    let packetSize: Int
    /// How often an isochronous or interrupt endpoint has a turn (`bInterval`).
    var interval = 0

    var forPage: [String: Any] { ["address": Int(address), "type": "\(kind)", "packetSize": packetSize] }
}
