import CoreBluetooth
import WebKit

/// Web Bluetooth's list of what no page may touch, whatever the user picks: keyboards and mice, security keys, ways to
/// replace a device's firmware, serial numbers. https://github.com/WebBluetoothCG/registries/blob/master/gatt_blocklist.txt
enum BluetoothBlocklist {
    private static let everything = Set([
        "1812", "00001530-1212-efde-1523-785feabcd123", "f000ffc0-0451-4000-b000-000000000000", "00060000", "fff9", "fffd", "fde2",
        "2a03", "2a25",
    ].map(BluetoothID.full))
    private static let writes = Set(["2a02", "2902", "2903"].map(BluetoothID.full))

    static func excludes(_ uuid: String) -> Bool { everything.contains(uuid) }
    static func excludesReading(_ uuid: String) -> Bool { everything.contains(uuid) }
    static func excludesWriting(_ uuid: String) -> Bool { everything.contains(uuid) || writes.contains(uuid) }

    /// iBeacons, which say where the user is.
    static func excludes(_ data: BluetoothFilter.Made) -> Bool {
        data.company == 0x4C && data.prefix.first == 0x02 && data.mask.first == 0xFF
    }
}

/// One of the filters a page gives. All it says has to fit.
struct BluetoothFilter {
    struct Made { let company: Int, prefix: [UInt8], mask: [UInt8] }
    var name: String?
    var namePrefix: String?
    var services: [String] = []
    var made: [Made] = []

    init?(_ message: [String: Any]) {
        name = message["name"] as? String
        namePrefix = message["namePrefix"] as? String
        services = message["services"] as? [String] ?? []
        for one in message["manufacturerData"] as? [[String: Any]] ?? [] {
            guard let company = one["company"] as? Int, let prefix = one["prefix"] as? [Int], let mask = one["mask"] as? [Int], prefix.count == mask.count else { return nil }
            made.append(Made(company: company, prefix: prefix.map { UInt8(clamping: $0) }, mask: mask.map { UInt8(clamping: $0) }))
        }
        guard name != nil || namePrefix?.isEmpty == false || !services.isEmpty || !made.isEmpty else { return nil }
    }

    var isBlocked: Bool { services.contains(where: BluetoothBlocklist.excludes) || made.contains(where: BluetoothBlocklist.excludes) }

    func matches(_ device: BluetoothSighting) -> Bool {
        if let name, !device.names.contains(name) { return false }
        if let namePrefix, !device.names.contains(where: { $0.hasPrefix(namePrefix) }) { return false }
        return services.allSatisfy(device.services.contains) && made.allSatisfy { wanted in
            guard let data = device.manufacturerData[wanted.company], data.count >= wanted.prefix.count else { return false }
            return zip(data, zip(wanted.prefix, wanted.mask)).allSatisfy { $0 & $1.1 == $1.0 & $1.1 }
        }
    }
}

/// What a page's `requestDevice()` looks for, and what has been heard so far.
@MainActor
final class BluetoothSearch {
    let filters: [BluetoothFilter]?
    let exclusions: [BluetoothFilter]
    let optionalServices: [String]
    private var heard: [UUID: BluetoothSighting] = [:]
    private var order: [UUID] = []

    init?(_ options: [String: Any]) {
        func read(_ key: String) -> [BluetoothFilter]? {
            guard let list = options[key] as? [[String: Any]] else { return [] }
            let filters = list.compactMap(BluetoothFilter.init)
            return filters.count == list.count ? filters : nil
        }
        guard let filters = read("filters"), let exclusions = read("exclusions"), filters.isEmpty == (options["all"] as? Bool ?? false) else { return nil }
        (self.filters, self.exclusions) = (filters.isEmpty ? nil : filters, exclusions)
        optionalServices = (options["optional"] as? [String] ?? []).filter { !BluetoothBlocklist.excludes($0) }
    }

    var isBlocked: Bool { ((filters ?? []) + exclusions).contains(where: \.isBlocked) }
    /// The services the page may use of the device it gets: those it named.
    var services: Set<String> { Set((filters ?? []).flatMap(\.services) + optionalServices) }
    /// To find devices that are connected already, and so don't advertise.
    var servicesToFind: Set<String> {
        filters.map { Set($0.flatMap(\.services)) } ?? Set(["1800", "180a", "180f"].map(BluetoothID.full)).union(optionalServices)
    }

    /// Whether the list looks different for it.
    func add(_ sighting: BluetoothSighting) -> Bool {
        guard var known = heard[sighting.id] else {
            order.append(sighting.id)
            heard[sighting.id] = sighting
            return fits(sighting)
        }
        let before = known
        known.add(sighting)
        heard[sighting.id] = known
        return fits(before) != fits(known) || before.names.first != known.names.first || before.isConnected != known.isConnected
    }

    private func fits(_ device: BluetoothSighting) -> Bool {
        (filters?.contains { $0.matches(device) } ?? true) && !exclusions.contains { $0.matches(device) }
    }

    /// Those that fit, in the order they were heard so the list keeps still, the nameless last.
    var found: [BluetoothSighting] {
        let fitting = order.compactMap { heard[$0] }.filter(fits)
        return fitting.filter { !$0.names.isEmpty } + fitting.filter(\.names.isEmpty)
    }
}

/// The Bluetooth devices the user picked for each site, and the services it named then. As in Chrome a site has to ask
/// again after a reload to get the device, so these are only kept until Tuff quits: they make it the same device, by the same ID.
@MainActor
final class BluetoothGrants {
    static let shared = BluetoothGrants()

    struct Grant {
        /// What the page knows the device by, which says nothing of the device to other sites.
        let id: String
        var name: String?
        var services: Set<String>
    }

    private var grants: [DevicePermissions.Site: [UUID: Grant]] = [:]

    func add(_ device: BluetoothSighting, services: Set<String>, for site: DevicePermissions.Site) -> Grant {
        var grant = grants[site]?[device.id] ?? Grant(id: Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(), name: nil, services: [])
        grant.services.formUnion(services)
        grant.name = device.names.first ?? grant.name
        grants[site, default: [:]][device.id] = grant
        return grant
    }

    func find(_ id: String, for site: DevicePermissions.Site) -> (device: UUID, grant: Grant)? {
        grants[site]?.first { $0.value.id == id }.map { ($0.key, $0.value) }
    }

    func remove(where gone: (DevicePermissions.Site) -> Bool) { grants = grants.filter { !gone($0.key) } }
}

/// One page's use of Web Bluetooth: what `PageBluetoothScript` asks, answered. The page only ever names things by the
/// numbers it was given here, for services it may use.
@MainActor
final class PageBluetooth: BluetoothLinkUser {
    /// Tests never use the Mac's own.
    static var radio: BluetoothRadio = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_BLUETOOTH_TEST"] != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return PretendRadio() }
        #endif
        return CoreRadio()
    }()

    /// Picks a device; nil when the user picked none. The tests answer it themselves.
    static var choose: (_ search: BluetoothSearch, _ site: DevicePermissions.Site, _ webView: WKWebView) async -> BluetoothSighting? = {
        await DeviceChooser.shared.choose($0, for: $1, in: $2)
    }

    private enum Attribute {
        case service(GATTService), characteristic(GATTCharacteristic), descriptor(GATTDescriptor, of: GATTCharacteristic)

        var object: AnyObject {
            switch self {
            case .service(let one): one
            case .characteristic(let one): one
            case .descriptor(let one, _): one
            }
        }
    }

    /// A device the page is connected to.
    private struct Connection {
        let link: BluetoothLink
        let id: String
        let session: Int
        var numbers: [ObjectIdentifier: Int] = [:]
    }

    private var connections: [UUID: Connection] = [:]
    /// Every device it has tried to connect to.
    private var asked: Set<UUID> = []
    private var attributes: [Int: (attribute: Attribute, device: UUID)] = [:]
    /// Never used twice in a run, so what a page kept of an earlier connection means nothing.
    private static var lastNumber = 0
    private var watching: PageDevices.Reply?
    private var events: [[Any]] = []

    var isConnected: Bool { !connections.isEmpty }

    /// Whether there is Bluetooth to ask for. It doesn't turn to it, which would have macOS ask the user on a page's say-so.
    static var isAvailable: Bool { radio.state != .unsupported }

    func perform(_ what: String, _ body: [String: Any], site: DevicePermissions.Site, reply: @escaping PageDevices.Reply) {
        switch what {
        case "watch":
            watching?([Any](), nil)
            watching = reply
            tell()
        case "connect", "disconnect", "services":
            guard let id = body["device"] as? String, let (device, grant) = BluetoothGrants.shared.find(id, for: site) else { return reply(nil, .bluetoothNotAuthorized) }
            switch what {
            case "connect": connect(device, grant, reply: reply)
            case "disconnect":
                forget(device)
                Self.radio.link(to: device)?.disconnect(self)
                reply(nil, nil)
            default: services(device, grant, only: body["uuid"] as? String, reply: reply)
            }
        default:
            guard let number = body["id"] as? Int, let (attribute, device) = attributes[number], let link = connections[device]?.link else {
                return reply(nil, .init(name: "InvalidStateError", message: "GATT \(what.contains("escriptor") ? "Descriptor" : "Characteristic") no longer exists."))
            }
            perform(what, attribute, body, on: link, device: device, reply: reply)
        }
    }

    private func connect(_ device: UUID, _ grant: BluetoothGrants.Grant, reply: @escaping PageDevices.Reply) {
        if let known = connections[device] { return reply(known.session, nil) }
        guard let link = Self.radio.link(to: device) else { return reply(nil, .bluetoothOutOfRange) }
        asked.insert(device)
        link.connect(self) { [self] problem in
            if let problem { return reply(nil, problem) }
            if connections[device] == nil {
                Self.lastNumber += 1
                connections[device] = Connection(link: link, id: grant.id, session: Self.lastNumber)
            }
            reply(connections[device]?.session, nil)
        }
    }

    private func services(_ device: UUID, _ grant: BluetoothGrants.Grant, only uuid: String?, reply: @escaping PageDevices.Reply) {
        let tip = "Tip: Add the service UUID to 'optionalServices' in requestDevice() options. https://goo.gl/HxfxSQ"
        guard !grant.services.isEmpty else {
            return reply(nil, .init(name: "SecurityError", message: "Origin is not allowed to access any service. \(tip)"))
        }
        if let uuid, !grant.services.contains(uuid) || BluetoothBlocklist.excludes(uuid) {
            return reply(nil, .init(name: "SecurityError", message: "Origin is not allowed to access the service. \(tip)"))
        }
        let none = DeviceProblem(name: "NotFoundError", message: uuid.map { "No Services matching UUID \($0) found in Device." } ?? "No Services found in device.")
        guard let link = connections[device]?.link else { return reply(nil, none) }
        link.discover { [self] all in
            let found = (all ?? []).filter { grant.services.contains($0.uuid) && !BluetoothBlocklist.excludes($0.uuid) && (uuid == nil || uuid == $0.uuid) }
            hand(found.map { (.service($0), ["uuid": $0.uuid]) }, of: device, or: none, reply: reply)
        }
    }

    private func perform(
        _ what: String, _ attribute: Attribute, _ body: [String: Any], on link: BluetoothLink, device: UUID, reply: @escaping PageDevices.Reply
    ) {
        let uuid = body["uuid"] as? String
        let settle: (DeviceProblem?) -> Void = { reply(nil, $0) }
        let came: (Result<Data, DeviceProblem>) -> Void = { result in
            switch result {
            case .success(let data): reply(data.base64EncodedString(), nil)
            case .failure(let problem): reply(nil, problem)
            }
        }
        func blocked(_ message: String) { reply(nil, .init(name: "SecurityError", message: "\(message) https://goo.gl/4NeimX")) }
        func data() -> Data? {
            (body["data"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap { $0.count <= 512 ? $0 : nil }
        }
        let noReading = "readValue() called on blocklisted object marked exclude-reads.", noWriting = "writeValue() called on blocklisted object marked exclude-writes."

        switch (what, attribute) {
        case ("characteristics", .service(let service)):
            if let uuid, BluetoothBlocklist.excludes(uuid) { return blocked("getCharacteristic(s) called with blocklisted UUID.") }
            let found = service.characteristics.filter { !BluetoothBlocklist.excludes($0.uuid) && (uuid == nil || uuid == $0.uuid) }
            let none = uuid.map { "No Characteristics matching UUID \($0) found in Service with UUID \(service.uuid)." } ?? "No Characteristics found in service."
            hand(found.map { (.characteristic($0), ["uuid": $0.uuid, "properties": Self.names($0.properties)]) }, of: device, or: .init(name: "NotFoundError", message: none), reply: reply)
        case ("descriptors", .characteristic(let characteristic)):
            if let uuid, BluetoothBlocklist.excludes(uuid) { return blocked("getDescriptor(s) called with blocklisted UUID.") }
            let found = characteristic.descriptors.filter { !BluetoothBlocklist.excludes($0.uuid) && (uuid == nil || uuid == $0.uuid) }
            let none = uuid.map { "No Descriptors matching UUID \($0) found in Characteristic with UUID \(characteristic.uuid)." } ?? "No Descriptors found in Characteristic."
            hand(found.map { (.descriptor($0, of: characteristic), ["uuid": $0.uuid]) }, of: device, or: .init(name: "NotFoundError", message: none), reply: reply)
        case ("read", .characteristic(let characteristic)):
            if BluetoothBlocklist.excludesReading(characteristic.uuid) { return blocked(noReading) }
            link.read(characteristic, done: came)
        case ("write", .characteristic(let characteristic)):
            if BluetoothBlocklist.excludesWriting(characteristic.uuid) { return blocked(noWriting) }
            guard let data = data() else { return reply(nil, .badRequest) }
            let how = body["how"] as? String
            link.write(data, to: characteristic, response: how == "with" ? true : how == "without" ? false : nil, done: settle)
        case ("notify", .characteristic(let characteristic)):
            guard body["on"] as? Bool == true else { return link.stopListening(self, to: characteristic) { reply(nil, nil) } }
            if BluetoothBlocklist.excludesReading(characteristic.uuid) { return blocked(noReading) }
            link.startListening(self, to: characteristic, done: settle)
        case ("readDescriptor", .descriptor(let descriptor, let characteristic)):
            if BluetoothBlocklist.excludesReading(descriptor.uuid) || BluetoothBlocklist.excludesReading(characteristic.uuid) { return blocked(noReading) }
            link.read(descriptor, done: came)
        case ("writeDescriptor", .descriptor(let descriptor, let characteristic)):
            if BluetoothBlocklist.excludesWriting(descriptor.uuid) || BluetoothBlocklist.excludesWriting(characteristic.uuid) { return blocked(noWriting) }
            guard let data = data() else { return reply(nil, .badRequest) }
            link.write(data, to: descriptor, done: settle)
        default: reply(nil, .badRequest)
        }
    }

    private static func names(_ properties: CBCharacteristicProperties) -> [String] {
        let all: [(CBCharacteristicProperties, String)] = [
            (.broadcast, "broadcast"), (.read, "read"), (.writeWithoutResponse, "writeWithoutResponse"), (.write, "write"), (.notify, "notify"),
            (.indicate, "indicate"), (.authenticatedSignedWrites, "authenticatedSignedWrites"),
        ]
        return all.filter { properties.contains($0.0) }.map(\.1)
    }

    /// Gives the page numbers for things.
    private func hand(_ found: [(Attribute, [String: Any])], of device: UUID, or none: DeviceProblem, reply: PageDevices.Reply) {
        guard !found.isEmpty, connections[device] != nil else { return reply(nil, none) }
        reply(found.map { attribute, info in
            let key = ObjectIdentifier(attribute.object)
            let number: Int
            if let known = connections[device]?.numbers[key] {
                number = known
            } else {
                Self.lastNumber += 1
                number = Self.lastNumber
                connections[device]?.numbers[key] = number
                attributes[number] = (attribute, device)
            }
            return info.merging(["id": number]) { $1 }
        }, nil)
    }

    // MARK: Word from the device

    func linkEnded(_ link: BluetoothLink) {
        guard let connection = connections[link.id] else { return }
        forget(link.id)
        events.append(["gone", connection.id, connection.session])
        tell()
    }

    func link(_ link: BluetoothLink, notified characteristic: GATTCharacteristic, _ data: Data) {
        guard let number = connections[link.id]?.numbers[ObjectIdentifier(characteristic)] else { return }
        events.append(["value", number, data.base64EncodedString()])
        tell()
    }

    private func tell() {
        guard !events.isEmpty, let reply = watching else { return }
        let told = events
        (events, watching) = ([], nil)
        reply(told, nil)
    }

    private func forget(_ device: UUID) {
        connections[device] = nil
        attributes = attributes.filter { $0.value.device != device }
    }

    /// The page was left.
    func end() {
        for device in asked { Self.radio.link(to: device)?.disconnect(self) }
        (connections, attributes, events) = ([:], [:], [])
        watching?(nil, .lost)
        watching = nil
    }
}
