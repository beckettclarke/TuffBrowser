import Foundation

/// A collection in a HID device's report descriptor, in the shape WebHID gives pages
/// (`HIDDevice.collections`).
struct HIDCollection: Equatable {
    enum ReportKind: String { case input, output, feature }

    struct Item: Equatable {
        /// The main item's own bits: constant, array / variable, relative, wrap, …
        var flags: UInt32
        /// Full usages (page in the high half). Empty when the item has a range.
        var usages: [UInt32]
        var usageRange: ClosedRange<UInt32>?
        var reportSize: Int
        var reportCount: Int
        var unitExponent: Int
        var unit: UInt32
        var logicalMinimum: Int
        var logicalMaximum: Int
        var physicalMinimum: Int
        var physicalMaximum: Int
    }

    struct Report: Equatable {
        var id: UInt8
        var items: [Item]
    }

    var usagePage: Int
    var usage: Int
    var type: Int
    var children: [HIDCollection] = []
    var inputReports: [Report] = []
    var outputReports: [Report] = []
    var featureReports: [Report] = []

    func reports(_ kind: ReportKind) -> [Report] {
        switch kind {
        case .input: inputReports
        case .output: outputReports
        case .feature: featureReports
        }
    }

    fileprivate mutating func add(_ item: Item, kind: ReportKind, id: UInt8) {
        func put(_ list: inout [Report]) {
            if let index = list.firstIndex(where: { $0.id == id }) {
                list[index].items.append(item)
            } else {
                list.append(Report(id: id, items: [item]))
            }
        }
        switch kind {
        case .input: put(&inputReports)
        case .output: put(&outputReports)
        case .feature: put(&featureReports)
        }
    }
}

/// Reads a HID report descriptor (USB HID 1.11, section 6.2.2). The bytes come from the device,
/// so nothing in them is trusted: a damaged descriptor gives what could be read before the damage.
enum HIDReportDescriptor {
    private struct Globals {
        var usagePage: UInt32 = 0
        var logicalMinimum = 0, logicalMaximum = 0
        var physicalMinimum = 0, physicalMaximum = 0
        var unitExponent = 0
        var unit: UInt32 = 0
        var reportSize = 0, reportCount = 0
        var reportID: UInt8 = 0
    }

    private struct Locals {
        /// Full usages (page in the high half), resolved against the active Usage Page when read.
        var usages: [UInt32] = []
        var minimum: UInt32?
        var maximum: UInt32?
    }

    private static let deepest = 32

    /// The top-level collections. A report is listed in the collection that holds it and in
    /// every collection around that one, as in Chrome.
    static func parse(_ data: Data) -> [HIDCollection] {
        let bytes = [UInt8](data)
        var globals = Globals(), saved: [Globals] = [], locals = Locals()
        var open: [HIDCollection] = [], done: [HIDCollection] = []
        var index = 0

        func resolveUsage(_ value: UInt32, size: Int) -> UInt32 {
            size == 4 ? value : (globals.usagePage << 16) | (value & 0xFFFF)
        }
        func close() {
            guard let last = open.popLast() else { return }
            if open.isEmpty { done.append(last) } else { open[open.count - 1].children.append(last) }
        }

        while index < bytes.count {
            let prefix = bytes[index]
            index += 1
            if prefix == 0xFE {
                // A long item: its size, its tag, then the data. None are defined.
                guard index < bytes.count else { break }
                index += 2 + Int(bytes[index])
                continue
            }
            let size = [0, 1, 2, 4][Int(prefix & 3)]
            guard index + size <= bytes.count else { break }
            var value: UInt32 = 0
            for offset in 0..<size { value |= UInt32(bytes[index + offset]) << UInt32(8 * offset) }
            index += size
            let signed: Int = switch size {
            case 1: Int(Int8(truncatingIfNeeded: value))
            case 2: Int(Int16(truncatingIfNeeded: value))
            default: Int(Int32(bitPattern: value))
            }

            switch prefix & 0xFC {
            // Main items
            case 0x80, 0x90, 0xB0:
                let kind: HIDCollection.ReportKind = prefix & 0xFC == 0x80 ? .input : prefix & 0xFC == 0x90 ? .output : .feature
                var range: ClosedRange<UInt32>?
                if let low = locals.minimum, let high = locals.maximum, low <= high { range = low...high }
                let item = HIDCollection.Item(
                    flags: value, usages: range == nil ? locals.usages : [], usageRange: range,
                    reportSize: globals.reportSize, reportCount: globals.reportCount,
                    unitExponent: globals.unitExponent, unit: globals.unit,
                    logicalMinimum: globals.logicalMinimum, logicalMaximum: globals.logicalMaximum,
                    physicalMinimum: globals.physicalMinimum, physicalMaximum: globals.physicalMaximum
                )
                for level in open.indices { open[level].add(item, kind: kind, id: globals.reportID) }
                locals = Locals()
            case 0xA0:
                guard open.count < deepest else { return done }
                let usage = locals.usages.first ?? locals.minimum ?? globals.usagePage << 16
                open.append(HIDCollection(usagePage: Int(usage >> 16), usage: Int(usage & 0xFFFF), type: Int(value & 0xFF)))
                locals = Locals()
            case 0xC0:
                close()
                locals = Locals()
            // Global items
            case 0x04: globals.usagePage = value & 0xFFFF
            case 0x14: globals.logicalMinimum = signed
            case 0x24: globals.logicalMaximum = signed
            case 0x34: globals.physicalMinimum = signed
            case 0x44: globals.physicalMaximum = signed
            // Four bits, the top one the sign.
            case 0x54: globals.unitExponent = nibble(value)
            case 0x64: globals.unit = value
            case 0x74: globals.reportSize = Int(value)
            case 0x84: if value >= 1 && value <= 255 { globals.reportID = UInt8(value) }
            case 0x94: globals.reportCount = Int(value)
            case 0xA4: if saved.count < deepest { saved.append(globals) }
            case 0xB4: if let last = saved.popLast() { globals = last }
            // Local items
            case 0x08: if locals.usages.count < 4096 { locals.usages.append(resolveUsage(value, size: size)) }
            case 0x18: locals.minimum = resolveUsage(value, size: size)
            case 0x28: locals.maximum = resolveUsage(value, size: size)
            default: break
            }
        }
        while !open.isEmpty { close() }
        return done
    }

    static func nibble(_ value: UInt32) -> Int {
        let bits = Int(value & 0xF)
        return bits > 7 ? bits - 16 : bits
    }
}

/// What a page may see and use of a HID device. Keyboards, mice and security keys are never
/// open to pages, whatever the user picks: a page that could read them could log what's typed
/// anywhere on the Mac or sign in as the user. The rules are WebHID's own list
/// (github.com/WICG/webhid/blob/main/blocklist.txt).
struct HIDAccess {
    struct Rule {
        var vendor: Int?
        var product: Int?
        var usagePage: Int?
        var usage: Int?
        var reportID: UInt8?
        var reportKind: HIDCollection.ReportKind?

        /// Members left out match anything.
        func covers(vendorID: Int, productID: Int) -> Bool {
            (vendor ?? vendorID) == vendorID && (product ?? productID) == productID
        }

        func covers(_ collection: HIDCollection) -> Bool {
            (usagePage ?? collection.usagePage) == collection.usagePage && (usage ?? collection.usage) == collection.usage
        }

        func covers(_ kind: HIDCollection.ReportKind, id: UInt8) -> Bool {
            (reportID ?? id) == id && (reportKind ?? kind) == kind
        }

        var isWholeCollection: Bool { reportID == nil && reportKind == nil }
    }

    static let blocklist: [Rule] = [
        Rule(usagePage: 0xF1D0),                // FIDO security keys
        Rule(usagePage: 0x01, usage: 0x02),     // Mouse
        Rule(usagePage: 0x01, usage: 0x06),     // Keyboard
        Rule(usagePage: 0x01, usage: 0x07),     // Keypad
        Rule(usagePage: 0x01, usage: 0x80),     // System control (sleep, power)
        Rule(vendor: 0x0B0E, usagePage: 0xFF00, reportID: 0x05, reportKind: .output), // Jabra
        Rule(vendor: 0x1D50, product: 0x60FC),  // OnlyKey
    ]

    /// The top-level collections a page is told about: all but the protected ones.
    let collections: [HIDCollection]
    /// Whether reports start with their ID.
    let numbered: Bool
    private let allowed: [HIDCollection.ReportKind: Set<UInt8>]
    /// Payload byte length of each report from the descriptor (excluding report ID).
    private let lengths: [HIDCollection.ReportKind: [UInt8: Int]]

    init(vendorID: Int, productID: Int, collections all: [HIDCollection]) {
        let rules = Self.blocklist.filter { $0.covers(vendorID: vendorID, productID: productID) }

        func prune(_ collection: HIDCollection) -> HIDCollection? {
            guard !rules.contains(where: { $0.isWholeCollection && $0.covers(collection) }) else { return nil }
            var copy = collection
            copy.children = collection.children.compactMap(prune)
            return copy
        }
        collections = all.compactMap(prune)

        var numbered = false
        var allowed: [HIDCollection.ReportKind: Set<UInt8>] = [:]
        var lengths: [HIDCollection.ReportKind: [UInt8: Int]] = [:]

        for kind in [HIDCollection.ReportKind.input, .output, .feature] {
            var open = Set<UInt8>(), blocked = Set<UInt8>()
            var bitCounts: [UInt8: Int] = [:]

            func collect(_ collection: HIDCollection, inheritedBlock: Bool) {
                let mine = rules.filter { $0.covers(collection) }
                let wholeBlocked = inheritedBlock || mine.contains(where: \.isWholeCollection)
                for report in collection.reports(kind) {
                    if report.id != 0 { numbered = true }
                    if wholeBlocked || mine.contains(where: { $0.covers(kind, id: report.id) }) {
                        blocked.insert(report.id)
                    } else {
                        open.insert(report.id)
                    }
                }
                for child in collection.children { collect(child, inheritedBlock: wholeBlocked) }
            }

            for collection in all {
                collect(collection, inheritedBlock: false)
                // Each item in a top-level collection (including nested ones) appears once on the top-level report.
                for report in collection.reports(kind) {
                    var bits = bitCounts[report.id] ?? 0
                    for item in report.items {
                        let (itemBits, overflow1) = max(0, item.reportSize).multipliedReportingOverflow(by: max(0, item.reportCount))
                        let (sum, overflow2) = bits.addingReportingOverflow(overflow1 ? (1 << 19) : itemBits)
                        bits = (overflow1 || overflow2) ? (1 << 19) : min(sum, 1 << 19)
                    }
                    bitCounts[report.id] = bits
                }
            }
            // A report shared by a protected collection (top-level or nested) and an open one stays protected.
            allowed[kind] = open.subtracting(blocked)
            lengths[kind] = bitCounts.mapValues { ($0 + 7) / 8 }
        }
        self.numbered = numbered
        self.allowed = allowed
        self.lengths = lengths
    }

    /// Only reports the device describes, outside protected collections.
    func allows(_ kind: HIDCollection.ReportKind, id: UInt8) -> Bool { allowed[kind]?.contains(id) ?? false }

    /// Declared payload byte length for a report (excluding any leading report ID).
    func reportLength(_ kind: HIDCollection.ReportKind, id: UInt8) -> Int? { lengths[kind]?[id] }
}

// MARK: - For pages

extension HIDCollection {
    /// WebHID's `HIDCollectionInfo`.
    var forPage: [String: Any] {
        [
            "usagePage": usagePage, "usage": usage, "type": type,
            "children": children.map(\.forPage),
            "inputReports": inputReports.map(\.forPage),
            "outputReports": outputReports.map(\.forPage),
            "featureReports": featureReports.map(\.forPage),
        ]
    }
}

extension HIDCollection.Report {
    var forPage: [String: Any] { ["reportId": Int(id), "items": items.map(\.forPage)] }
}

extension HIDCollection.Item {
    var forPage: [String: Any] {
        func bit(_ index: UInt32) -> Bool { flags >> index & 1 == 1 }
        func power(_ index: UInt32) -> Int { HIDReportDescriptor.nibble(unit >> (4 * index)) }
        let system: String = switch unit & 0xF {
        case 0: "none"
        case 1: "si-linear"
        case 2: "si-rotation"
        case 3: "english-linear"
        case 4: "english-rotation"
        case 0xF: "vendor-defined"
        default: "reserved"
        }
        var info: [String: Any] = [
            "isConstant": bit(0), "wrap": bit(3), "hasNull": bit(6), "isVolatile": bit(7), "isBufferedBytes": bit(8),
            "isRange": usageRange != nil, "strings": [String](),
        ]
        // These bits say the opposite: variable, relative, non-linear, no preferred state.
        for (key, index) in [("isArray", 1), ("isAbsolute", 2), ("isLinear", 4), ("hasPreferredState", 5)] as [(String, UInt32)] {
            info[key] = !bit(index)
        }
        let numbers: [String: Int] = [
            "reportSize": reportSize, "reportCount": reportCount, "unitExponent": unitExponent,
            "logicalMinimum": logicalMinimum, "logicalMaximum": logicalMaximum,
            "physicalMinimum": physicalMinimum, "physicalMaximum": physicalMaximum,
        ]
        for (key, value) in numbers { info[key] = value }
        info["unitSystem"] = system
        for (index, factor) in ["Length", "Mass", "Time", "Temperature", "Current", "LuminousIntensity"].enumerated() {
            info["unitFactor\(factor)Exponent"] = power(UInt32(index + 1))
        }
        if let usageRange {
            info["usageMinimum"] = Int(usageRange.lowerBound)
            info["usageMaximum"] = Int(usageRange.upperBound)
        } else {
            info["usages"] = usages.map(Int.init)
        }
        return info
    }
}
