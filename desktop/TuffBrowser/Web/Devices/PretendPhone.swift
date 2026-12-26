#if DEBUG
import Foundation

/// A phone in fastboot mode that isn't there: answers WebUSB as an Android bootloader does, so
/// flashing pages can be tried without hardware (`TUFF_USB_TEST_PHONE=1`, and the tests).
/// "Restarting" it unplugs it and plugs it back in.
///
/// Beside fastboot (interface 0) it has a storage interface no page may have (1), one with two
/// settings (2), the second with isochronous endpoints, and vendor requests to try transfers with.
final class PretendPhone: USBHardware {
    private struct Reading { let length: Int; let done: (USBOutcome) -> Void }

    private let queue = DispatchQueue(label: "Tuff.PretendPhone")
    private var isOpen = false
    private var configured: Int?
    private var claimed: Set<Int> = []
    private var alternate = 0
    private var answers: [Data] = []
    private var readings: [Reading] = []
    private var halted = false
    /// How much more of an image is on its way.
    private var expected = 0
    private var image = Data()
    private var unlocked = false
    private var id: UInt64 = 0

    /// What was written to each partition, and every command.
    private var written: [String: Data] = [:]
    private var commands: [String] = []

    var flashed: [String: Data] { queue.sync { written } }
    var heard: [String] { queue.sync { commands } }
    var isInUse: Bool { queue.sync { isOpen || !claimed.isEmpty } }

    init(configured: Int? = 1) { self.configured = configured }

    func device(id: UInt64) -> AttachedDevice {
        queue.sync { self.id = id }
        return AttachedDevice(
            id: id, kind: .usb, physicalID: id, vendorID: 0x18D1, productID: 0x4EE0, serialNumber: "PRETEND1", name: "Pretend Phone",
            usb: USBDescription(
                manufacturer: "Google", usbVersion: 0x0210, deviceVersion: 0x0104,
                configurations: [USBConfiguration.parse(Self.descriptor, names: [0: "fastboot"])].compactMap { $0 },
                activeConfiguration: queue.sync { configured }
            ),
            pretend: self
        )
    }

    static let descriptor = Data([
        9, 2, 87, 0, 3, 1, 4, 0x80, 250,
        9, 4, 0, 0, 2, 0xFF, 0x42, 0x03, 4, 7, 5, 0x81, 2, 0x00, 0x02, 0, 7, 5, 0x02, 2, 0x00, 0x02, 0,
        9, 4, 1, 0, 1, 0x08, 0x06, 0x50, 0, 7, 5, 0x83, 2, 0x00, 0x02, 0,
        9, 4, 2, 0, 0, 0xFF, 0, 0, 0, 9, 4, 2, 1, 3, 0xFF, 0, 0, 0, 7, 5, 0x84, 3, 8, 0, 10,
        7, 5, 0x85, 1, 64, 0, 1, 7, 5, 0x06, 1, 64, 0, 1,
    ])

    // MARK: USBHardware

    var canConfigure: Bool { true }
    func open() -> Bool { queue.sync { defer { isOpen = true }; return !isOpen } }
    func configuration() -> Int? { queue.sync { configured } }
    func configure(_ value: Int) -> Bool { queue.sync { configured = value; return true } }
    func claim(_ interface: Int) -> Bool { queue.sync { claimed.insert(interface).inserted } }
    func select(_ interface: Int, alternate: Int) -> Bool { queue.sync { self.alternate = alternate; return true } }
    func clearHalt(_ endpoint: UInt8) -> Bool { queue.sync { halted = false; return true } }

    func release(_ interface: Int) {
        queue.sync {
            claimed.remove(interface)
            if interface == 0 { endReadings(.cancelled) }
        }
    }

    func close() {
        queue.sync {
            endReadings(.cancelled)
            (isOpen, claimed, answers, expected) = (false, [], [], 0)
        }
    }

    private func endReadings(_ status: USBOutcome.Status) {
        let waiting = readings
        readings = []
        waiting.forEach { $0.done(USBOutcome(status: status)) }
    }

    /// Request 0x51 gives back its value and index, or takes data; anything else is refused.
    func control(_ setup: USBSetup, data: Data, length: Int?, done: @escaping (USBOutcome) -> Void) {
        queue.async {
            guard setup.request == 0x51 else { return done(USBOutcome(status: .stall)) }
            guard let length else { return done(USBOutcome(status: .ok, count: data.count)) }
            let bytes = Data([setup.requestType(incoming: true), setup.request, UInt8(setup.value & 0xFF), UInt8(setup.value >> 8), UInt8(setup.index & 0xFF)])
            done(USBOutcome(status: .ok, data: bytes.prefix(length)))
        }
    }

    /// Fills each packet but its last byte with the packet's number; the second going out is refused.
    func isochronous(_ endpoint: USBEndpoint, data: Data, lengths: [Int], done: @escaping (USBOutcome) -> Void) {
        queue.async {
            var outcome = USBOutcome(status: .ok)
            for (index, length) in lengths.enumerated() {
                if endpoint.address & 0x80 != 0 {
                    outcome.data.append(Data(repeating: UInt8(index + 1), count: length - 1) + [0])
                    outcome.packets.append((.ok, length - 1))
                } else {
                    outcome.packets.append(index == 1 ? (.stall, 0) : (.ok, length))
                }
            }
            done(outcome)
        }
    }

    func text(_ index: UInt8) -> String? { index == 4 ? "Everything" : nil }

    var refusesReset = false

    func reset() -> Bool {
        if refusesReset { return false }
        close()
        restart(after: 0)
        return true
    }

    func transfer(_ endpoint: UInt8, data: Data, length: Int, done: @escaping (USBOutcome) -> Void) {
        queue.async { [self] in
            if endpoint == 0x84 { return done(USBOutcome(status: .ok, data: Data([7]))) }
            if endpoint & 0x80 != 0 {
                if halted { return done(USBOutcome(status: .stall)) }
                readings.append(Reading(length: length, done: done))
                return deliver()
            }
            hear(data)
            done(USBOutcome(status: .ok, count: data.count))
        }
    }

    private func deliver() {
        while !readings.isEmpty, !answers.isEmpty {
            let reading = readings.removeFirst(), answer = answers.removeFirst()
            reading.done(USBOutcome(status: answer.count > reading.length ? .babble : .ok, data: answer.prefix(reading.length)))
        }
    }

    // MARK: Fastboot

    private func say(_ text: String) {
        answers.append(Data(text.utf8))
        deliver()
    }

    private func hear(_ data: Data) {
        if expected > 0 {
            image.append(data)
            expected -= data.count
            if expected <= 0 { say("OKAY") }
            return
        }
        let command = String(decoding: data, as: UTF8.self)
        commands.append(command)
        let parts = command.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "getvar":
            let known = [
                "product": "pretend", "unlocked": unlocked ? "yes" : "no", "max-download-size": "0x1000000", "is-userspace": "no",
                "current-slot": "a", "slot-count": "2", "serialno": "PRETEND1", "secure": "yes",
            ]
            say(known[parts.last ?? ""].map { "OKAY" + $0 } ?? "FAILunknown variable")
        case "download":
            expected = Int(parts.last ?? "", radix: 16) ?? 0
            image = Data()
            say("DATA" + (parts.last ?? ""))
        case "flash":
            written[parts.last ?? "", default: Data()].append(image)
            say("INFOwriting")
            say("OKAY")
        case "flashing unlock", "flashing lock":
            unlocked = command == "flashing unlock"
            say("OKAY")
        case "halt":
            halted = true
            endReadings(.stall)
        case "reboot-bootloader", "reboot":
            say("OKAY")
            restart(after: 0.3)
        default: say("FAILunknown command")
        }
    }

    private func restart(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            let old = queue.sync { id }
            DeviceRegistry.shared.removeStandIn(old)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { DeviceRegistry.shared.addStandIn(self.device(id: old + 1000)) }
        }
    }
}
#endif
