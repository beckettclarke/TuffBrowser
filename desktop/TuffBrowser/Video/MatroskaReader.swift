import Foundation

/// Finds the frames in a Matroska file (`.mkv`, `.webm`).
struct MatroskaReader {
    private let file: FileWindow
    private let isCancelled: () -> Bool
    private var index = MediaIndex()
    private var scale: UInt64 = 1_000_000
    private var statedDuration = 0.0
    private var positions: [Int: Int] = [:]
    private var subtitlePositions: [Int: Int] = [:]
    /// Bytes at the start of every frame that the file keeps once, in the track's header.
    private var stripped: Set<Int> = []
    private var lastEnd: Int64 = 0
    /// The most one frame can last, in the file's units (which may be nanoseconds).
    private static let longestStep: UInt64 = 1 << 40

    static func read(_ url: URL, isCancelled: @escaping () -> Bool = { false }) throws -> MediaIndex {
        var reader = try MatroskaReader(file: FileWindow(url), isCancelled: isCancelled)
        return try reader.run()
    }

    private init(file: FileWindow, isCancelled: @escaping () -> Bool) {
        self.file = file
        self.isCancelled = isCancelled
    }

    private struct Element { var id: UInt32; var body: Int64; var end: Int64; var open: Bool }

    /// The element at `at`. One of unknown length (a live recording's) ends with its parent.
    private func element(_ at: Int64, limit: Int64) -> Element? {
        guard at < limit, let first = file.byte(at), first != 0 else { return nil }
        let idLength = first.leadingZeroBitCount + 1
        guard idLength <= 4, let id = file.uint(at, idLength), let lead = file.byte(at + Int64(idLength)), lead != 0 else { return nil }
        let sizeLength = lead.leadingZeroBitCount + 1
        guard let raw = file.uint(at + Int64(idLength), sizeLength) else { return nil }
        let mask = (UInt64(1) << (7 * UInt64(sizeLength))) - 1
        let body = at + Int64(idLength + sizeLength)
        let length = raw & mask
        guard body <= limit else { return nil }
        if length == mask { return Element(id: UInt32(id), body: body, end: limit, open: true) }
        guard length <= UInt64(Int64.max / 2) else { return nil }
        return Element(id: UInt32(id), body: body, end: min(limit, body + Int64(length)), open: false)
    }

    private func children(_ parent: Element, _ each: (Element) throws -> Void) rethrows {
        var at = parent.body
        while let child = element(at, limit: parent.end) {
            try each(child)
            at = child.end
        }
    }

    private func uint(_ e: Element) -> UInt64 { file.uint(e.body, min(8, Int(e.end - e.body))) ?? 0 }
    /// A number that is only believable up to `limit`.
    private func int(_ e: Element, upTo limit: UInt64) -> Int { Int(min(uint(e), limit)) }
    private func text(_ e: Element) -> String {
        guard let data = file.data(e.body, min(4096, Int(e.end - e.body))) else { return "" }
        return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
    }
    private func float(_ e: Element) -> Double {
        switch e.end - e.body {
        case 4: Double(Float(bitPattern: UInt32(uint(e))))
        case 8: Double(bitPattern: uint(e))
        default: 0
        }
    }

    private mutating func run() throws -> MediaIndex {
        guard let header = element(0, limit: file.size), header.id == 0x1A45DFA3,
              let segment = element(header.end, limit: file.size), segment.id == 0x18538067 else {
            throw MediaIndex.Failure.notThisFormat
        }
        var at = segment.body
        while let e = element(at, limit: segment.end) {
            at = e.end
            switch e.id {
            case 0x1549A966: // Info
                children(e) {
                    if $0.id == 0x2AD7B1 { scale = max(1, uint($0)) }
                    if $0.id == 0x4489 { statedDuration = float($0) }
                }
                index.timescale = max(1, Int64(1_000_000_000 / scale))
            case 0x1654AE6B where index.tracks.isEmpty: // Tracks
                children(e) { if $0.id == 0xAE { readTrack($0) } }
            case 0x1F43B675: // Cluster
                if isCancelled() { throw MediaIndex.Failure.cancelled }
                at = readCluster(e)
            default:
                break
            }
        }
        guard !index.tracks.isEmpty else { throw MediaIndex.Failure.damaged }
        if !stripped.isEmpty {
            // Frames missing their first bytes can't be pointed at as they are.
            for i in index.tracks.indices where stripped.contains(index.tracks[i].number) { index.tracks[i].codec = .other }
        }
        let unit = 1 / Double(index.timescale)
        index.duration = max(statedDuration * unit, Double(lastEnd) * unit)
        for i in index.subtitles.indices { index.subtitles[i].cues.sort { $0.start < $1.start } }
        index.subtitles.removeAll { $0.cues.isEmpty }
        return index.tidied()
    }

    private mutating func readTrack(_ e: Element) {
        var track = MediaIndex.Track(number: 0, kind: .video, codec: .other, codecName: "")
        var type: UInt64 = 0
        var language: String?
        var displayUnit: UInt64 = 0
        var strips = false
        children(e) { c in
            switch c.id {
            case 0xD7: track.number = int(c, upTo: 1 << 56)
            case 0x83: type = uint(c)
            case 0x86: track.codecName = text(c)
            case 0x63A2: track.setup = file.data(c.body, min(1 << 20, Int(c.end - c.body))) ?? Data()
            case 0x22B59C: if language == nil { language = text(c) }
            case 0x22B59D: language = text(c)
            case 0x536E: track.name = text(c)
            case 0x88: track.isDefault = uint(c) != 0
            case 0x23E383: track.frameDuration = Int64(min(uint(c) / scale, Self.longestStep))
            case 0xE0:
                children(c) { v in
                    switch v.id {
                    case 0xB0: track.width = int(v, upTo: 65535)
                    case 0xBA: track.height = int(v, upTo: 65535)
                    case 0x54B0: track.displayWidth = int(v, upTo: 65535)
                    case 0x54BA: track.displayHeight = int(v, upTo: 65535)
                    case 0x54B2: displayUnit = uint(v)
                    case 0x55B0:
                        var colour = (primaries: 2, transfer: 2, matrix: 2, full: false)
                        children(v) { k in
                            switch k.id {
                            case 0x55B1: colour.matrix = int(k, upTo: 255)
                            case 0x55B9: colour.full = uint(k) == 2
                            case 0x55BA: colour.transfer = int(k, upTo: 255)
                            case 0x55BB: colour.primaries = int(k, upTo: 255)
                            default: break
                            }
                        }
                        if colour.primaries != 2 || colour.transfer != 2 { track.colour = colour }
                    default: break
                    }
                }
            case 0xE1:
                children(c) { a in
                    if a.id == 0xB5 { track.sampleRate = float(a) }
                    if a.id == 0x9F { track.channels = int(a, upTo: 255) }
                }
            case 0x6D80: strips = true
            default: break
            }
        }
        // Display sizes in centimetres or as a ratio say nothing about pixels.
        if displayUnit != 0 { track.displayWidth = 0; track.displayHeight = 0 }
        track.language = language ?? "eng"
        if !(1...768_000).contains(track.sampleRate) { track.sampleRate = 8000 }
        track.entry = file.data(e.body, min(1 << 20, Int(e.end - e.body))) ?? Data()
        track.codec = Self.codec(track.codecName, setup: track.setup)
        switch type {
        case 1, 2:
            track.kind = type == 1 ? .video : .audio
            if strips { stripped.insert(track.number) }
            positions[track.number] = index.tracks.count
            index.tracks.append(track)
        case 17 where !strips && ["S_TEXT/UTF8", "S_TEXT/ASS", "S_TEXT/SSA", "S_TEXT/WEBVTT", "S_ASS", "S_SSA"].contains(track.codecName):
            subtitlePositions[track.number] = index.subtitles.count
            index.subtitles.append(.init(language: track.language, name: track.name, isDefault: track.isDefault, cues: []))
            if track.codecName.hasSuffix("ASS") || track.codecName.hasSuffix("SSA") { styled.insert(track.number) }
        default: break
        }
    }

    private var styled: Set<Int> = []

    static func codec(_ name: String, setup: Data) -> MediaIndex.Codec {
        switch name {
        case "V_MPEG4/ISO/AVC": setup.count > 6 ? .h264 : .other
        case "V_MPEGH/ISO/HEVC": setup.count > 22 ? .hevc : .other
        case "V_VP9": .vp9
        case "V_AV1": setup.count >= 4 ? .av1 : .other
        case "V_VP8": .vp8
        case "A_OPUS": setup.count >= 19 ? .opus : .other
        case "A_VORBIS": .vorbis
        case "A_AC3": .ac3
        case "A_EAC3": .eac3
        case "A_FLAC": setup.count >= 42 ? .flac : .other
        case "A_MPEG/L3": .mp3
        default: name.hasPrefix("A_AAC") && setup.count >= 2 ? .aac : .other
        }
    }

    /// Reads a cluster's blocks; returns where the next element is (a cluster of unknown length
    /// ends where one that can't be inside it starts).
    private mutating func readCluster(_ cluster: Element) -> Int64 {
        var time: Int64 = 0
        var at = cluster.body
        while let e = element(at, limit: cluster.end) {
            switch e.id {
            case 0xE7: time = Int64(min(uint(e), 1 << 60))
            case 0xA3: readBlock(e, clusterTime: time, isKey: nil, duration: nil)
            case 0xA0:
                var block: Element?
                var duration: Int64?
                var refers = false
                children(e) {
                    if $0.id == 0xA1 { block = $0 }
                    if $0.id == 0x9B { duration = Int64(min(uint($0), Self.longestStep)) }
                    if $0.id == 0xFB { refers = true }
                }
                if let block { readBlock(block, clusterTime: time, isKey: !refers, duration: duration) }
            case 0x1F43B675, 0x1C53BB6B, 0x1254C367, 0x1043A770, 0x1941A469, 0x114D9B74, 0x1549A966, 0x1654AE6B:
                if cluster.open { return at }
            default: break
            }
            at = e.end
        }
        return cluster.open ? file.size : cluster.end
    }

    private mutating func readBlock(_ e: Element, clusterTime: Int64, isKey: Bool?, duration: Int64?) {
        guard let lead = file.byte(e.body), lead != 0 else { return }
        let numberLength = lead.leadingZeroBitCount + 1
        guard let raw = file.uint(e.body, numberLength),
              let relative = file.uint(e.body + Int64(numberLength), 2),
              let flags = file.byte(e.body + Int64(numberLength) + 2) else { return }
        let number = Int(truncatingIfNeeded: raw & ((UInt64(1) << (7 * UInt64(numberLength))) - 1))
        let time = clusterTime + Int64(Int16(bitPattern: UInt16(relative)))
        let start = e.body + Int64(numberLength) + 3

        if let slot = subtitlePositions[number] {
            guard e.end - start < 1 << 16, let data = file.data(start, Int(e.end - start)) else { return }
            let text = Self.subtitleText(String(decoding: data, as: UTF8.self), styled: styled.contains(number))
            guard !text.isEmpty else { return }
            let unit = 1 / Double(index.timescale)
            index.subtitles[slot].cues.append(.init(start: Double(time) * unit, end: Double(time + (duration ?? 3 * index.timescale)) * unit, text: text))
            return
        }
        guard let slot = positions[number] else { return }
        let key = index.tracks[slot].kind == .audio || (isKey ?? (flags & 0x80 != 0))
        let frames = laced(start, end: e.end, lacing: (flags >> 1) & 3)
        let step = index.tracks[slot].frameDuration
        for (i, frame) in frames.enumerated() {
            let shown = time + Int64(i) * step
            index.tracks[slot].samples.append(.init(offset: frame.offset, size: frame.size, time: shown, isKey: key))
            lastEnd = max(lastEnd, shown + (duration ?? step))
        }
    }

    /// The frames in a block: one, or several laced together (often done for sound).
    private func laced(_ start: Int64, end: Int64, lacing: UInt8) -> [(offset: Int64, size: Int)] {
        guard end > start else { return [] }
        guard lacing != 0, let more = file.byte(start) else { return [(start, Int(end - start))] }
        var at = start + 1
        let count = Int(more) + 1, room = Int(end - start)
        var sizes: [Int] = []
        switch lacing {
        case 1: // Xiph
            for _ in 0..<(count - 1) {
                var size = 0
                while at < end, let b = file.byte(at) { at += 1; size += Int(b); if b != 255 { break } }
                sizes.append(size)
            }
        case 3: // EBML
            for i in 0..<(count - 1) {
                guard let lead = file.byte(at), lead != 0 else { return [] }
                let length = lead.leadingZeroBitCount + 1
                guard let raw = file.uint(at, length) else { return [] }
                at += Int64(length)
                let value = Int64(raw & ((UInt64(1) << (7 * UInt64(length))) - 1))
                sizes.append(i == 0 ? Int(value) : (sizes.last ?? 0) + Int(value - ((Int64(1) << (7 * Int64(length) - 1)) - 1)))
                guard (0...room).contains(sizes[i]) else { return [] }
            }
        default:
            sizes = Array(repeating: Int(end - at) / count, count: count - 1)
        }
        guard at <= end, sizes.allSatisfy({ (0...room).contains($0) }) else { return [] }
        let last = Int(end - at) - sizes.reduce(0, +)
        guard last >= 0 else { return [] }
        var frames: [(offset: Int64, size: Int)] = []
        for size in sizes + [last] {
            if size > 0 { frames.append((at, size)) }
            at += Int64(size)
        }
        return frames
    }

    /// A subtitle's words, without its styling.
    static func subtitleText(_ raw: String, styled: Bool) -> String {
        var text = raw
        if styled {
            // ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            let parts = raw.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard parts.count == 9 else { return "" }
            text = String(parts[8])
            // Drawings (`\p1`) are shapes, not words.
            if text.range(of: #"\{[^}]*\\p[1-9]"#, options: .regularExpression) != nil { return "" }
            text = text.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: " ")
        }
        return text.replacingOccurrences(of: #"</?[A-Za-z][^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
