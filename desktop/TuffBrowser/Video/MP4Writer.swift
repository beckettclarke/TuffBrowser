import Foundation

/// Makes MP4 headers for the frames of a `MediaIndex`.
enum MP4Writer {
    enum Failure: Error { case nothingToPlay, unreadable }

    /// What goes in front of the original file to make it an MP4: `header + the whole file` is one,
    /// the file being a single `mdat` that the header's offsets point into.
    static func header(for index: MediaIndex, file: FileWindow) throws -> Data {
        guard let video = index.video, video.codec.fitsMP4 else { throw Failure.nothingToPlay }
        let chosen = [video] + index.playableAudio
        let span = 0.0...max(index.duration, 0.001)
        // The offsets take 8 bytes each whatever they are, so the first pass gives the length.
        let length = try movie(chosen, index: index, span: span, file: file) { $0 }.count
        let start = Int64(fileType.count + length + 16)
        return try fileType + movie(chosen, index: index, span: span, file: file) { $0 + start } + mediaData(size: file.size)
    }

    /// Writes the part of the video in `span` to a file of its own, frames copied as they are. It
    /// starts on the key frame before, which players are told to skip past.
    static func clip(_ index: MediaIndex, span: ClosedRange<Double>, file: FileWindow, to url: URL, isCancelled: () -> Bool = { false }) throws {
        guard var video = index.video, video.codec.fitsMP4 else { throw Failure.nothingToPlay }
        video.samples = cut(video.samples, span: span, timescale: index.timescale)
        guard !video.samples.isEmpty else { throw Failure.nothingToPlay }
        var chosen = [video]
        for var track in index.playableAudio {
            track.samples = cut(track.samples, span: span, timescale: index.timescale)
            if !track.samples.isEmpty { chosen.append(track) }
        }
        let order = interleaved(chosen)
        var place: [Int64: Int64] = [:]
        var total: Int64 = 0
        for sample in order { place[sample.offset] = total; total += Int64(sample.size) }
        let length = try movie(chosen, index: index, span: span, file: file) { $0 }.count
        let start = Int64(fileType.count + length + 16)
        let head = try fileType + movie(chosen, index: index, span: span, file: file) { (place[$0] ?? 0) + start } + mediaData(size: total)
        try write(head, order, from: file, to: url, isCancelled: isCancelled)
    }

    static func write(_ head: Data, _ samples: [MediaIndex.Sample], from file: FileWindow, to url: URL, isCancelled: () -> Bool) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure.unreadable }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var pending = head
        for sample in samples {
            guard let data = file.data(sample.offset, sample.size) else { throw Failure.unreadable }
            pending.append(data)
            if pending.count > 4 << 20 {
                if isCancelled() { throw MediaIndex.Failure.cancelled }
                try out.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try out.write(contentsOf: pending)
    }

    /// The frames needed to show `span`: from the last key frame at or before its start.
    static func cut(_ samples: [MediaIndex.Sample], span: ClosedRange<Double>, timescale: Int64) -> [MediaIndex.Sample] {
        let from = Int64((span.lowerBound * Double(timescale)).rounded(.down))
        let to = Int64((span.upperBound * Double(timescale)).rounded(.up))
        let first = samples.lastIndex { $0.isKey && $0.time <= from } ?? samples.firstIndex { $0.isKey } ?? 0
        guard let last = samples.lastIndex(where: { $0.time < to }), last >= first else { return [] }
        return Array(samples[first...last])
    }

    static func interleaved(_ tracks: [MediaIndex.Track]) -> [MediaIndex.Sample] {
        // By when each is needed; a track's own order (which isn't by time, with B-frames) stays.
        var all: [(time: Int64, track: Int, place: Int, sample: MediaIndex.Sample)] = []
        for (t, track) in tracks.enumerated() {
            var latest = Int64.min
            for (i, sample) in track.samples.enumerated() {
                latest = max(latest, sample.time)
                all.append((latest, t, i, sample))
            }
        }
        all.sort { ($0.time, $0.track, $0.place) < ($1.time, $1.track, $1.place) }
        return all.map(\.sample)
    }

    // MARK: Boxes

    private static let movieScale: Int64 = 90_000
    private static let fileType = box("ftyp", join(Data("isom".utf8), be32(512), Data("isomiso2mp41".utf8)))

    private static func mediaData(size: Int64) -> Data { join(be32(1), Data("mdat".utf8), be64(size + 16)) }

    private static func movie(
        _ tracks: [MediaIndex.Track], index: MediaIndex, span: ClosedRange<Double>, file: FileWindow, place: (Int64) -> Int64
    ) throws -> Data {
        let length = Int64((span.upperBound - span.lowerBound) * Double(movieScale))
        let sounds = tracks.filter { $0.kind == .audio }
        let mainSound = sounds.first(where: \.isDefault)?.number ?? sounds.first?.number
        var body = box("mvhd", join(
            be32(1 << 24), be64(0), be64(0), be32(Int(movieScale)), be64(length), be32(0x10000), be16(0x100),
            Data(count: 10), matrix, Data(count: 24), be32(tracks.count + 1)
        ))
        for (i, track) in tracks.enumerated() {
            body.append(try trackBox(track, id: i + 1, enabled: track.kind == .video || track.number == mainSound,
                                 index: index, span: span, movieLength: length, file: file, place: place))
        }
        return box("moov", body)
    }

    private static func trackBox(
        _ track: MediaIndex.Track, id: Int, enabled: Bool, index: MediaIndex, span: ClosedRange<Double>, movieLength: Int64,
        file: FileWindow, place: (Int64) -> Int64
    ) throws -> Data {
        let isVideo = track.kind == .video
        let format = try SampleFormat(track, file: file)
        let scale = isVideo ? index.timescale : Int64(format.rate)
        var shown = track.samples.map { MediaIndex.scaled($0.time, by: scale, over: index.timescale) }
        if !isVideo, format.frameLength > 0 {
            // A container's times are rounded to a millisecond; sound needs them even.
            for i in shown.indices.dropFirst() {
                let next = shown[i - 1] + format.frameLength
                if abs(shown[i] - next) <= max(format.frameLength, scale / 300) { shown[i] = next }
            }
        }

        // The order frames are decoded in, spaced as they are shown.
        var decoded = shown.sorted()
        for i in decoded.indices.dropFirst() where decoded[i] <= decoded[i - 1] { decoded[i] = decoded[i - 1] + 1 }
        let origin = decoded[0]
        let delay = zip(decoded, shown).reduce(Int64(0)) { max($0, $1.0 - $1.1) }
        let typical = shown.count > 1 ? max(1, (decoded[decoded.count - 1] - origin) / Int64(decoded.count - 1)) : max(1, format.frameLength)
        let mediaLength = decoded[decoded.count - 1] - origin + typical

        // Where the span starts and ends within these frames.
        let from = Int64(span.lowerBound * Double(scale)), to = Int64(span.upperBound * Double(scale))
        let earliest = shown.min() ?? 0
        let first = max(from, earliest)
        let wait = MediaIndex.scaled(max(0, earliest - from), by: movieScale, over: scale)
        let playing = MediaIndex.scaled(max(1, min(to, (shown.max() ?? 0) + typical) - first), by: movieScale, over: scale)
        var edits = Data()
        if wait > 0 { edits.append(join(be64(wait), be64(-1), be32(0x10000))) }
        edits.append(join(be64(playing), be64(first - origin + delay), be32(0x10000)))

        var width = track.width, height = track.height
        var aspect = (1, 1)
        if isVideo, track.displayWidth > 0, track.displayHeight > 0, width > 0, height > 0 {
            let a = track.displayWidth * height, b = track.displayHeight * width
            if abs(Double(a) / Double(b) - 1) > 0.005 {
                let d = gcd(a, b)
                aspect = (a / d, b / d)
                width = track.displayWidth
                height = track.displayHeight
            }
        }
        let flags = enabled ? 7 : 6
        let head = box("tkhd", join(
            be32(1 << 24 | flags), be64(0), be64(0), be32(id), be32(0), be64(movieLength), Data(count: 8),
            be16(0), be16(isVideo ? 0 : 1), be16(isVideo ? 0 : 0x100), be16(0), matrix,
            be32(isVideo ? width << 16 : 0), be32(isVideo ? height << 16 : 0)
        ))
        let mediaHead = box("mdhd", join(be32(1 << 24), be64(0), be64(0), be32(Int(scale)), be64(mediaLength), be16(language(track.language)), be16(0)))
        let handler = box("hdlr", join(be32(0), be32(0), Data((isVideo ? "vide" : "soun").utf8), Data(count: 12), Data(track.name.utf8), Data([0])))
        let kindHead = isVideo ? box("vmhd", join(be32(1), Data(count: 8))) : box("smhd", join(be32(0), be32(0)))
        let place1 = box("dinf", box("dref", join(be32(0), be32(1), box("url ", be32(1)))))

        // Tables: how long each frame lasts, how much later than it is decoded it shows, key
        // frames, sizes and places.
        var spacing: [(Int, Int64)] = []
        var offsets: [(Int, Int64)] = []
        for i in decoded.indices {
            let gap = i + 1 < decoded.count ? decoded[i + 1] - decoded[i] : typical
            if spacing.last?.1 == gap { spacing[spacing.count - 1].0 += 1 } else { spacing.append((1, gap)) }
            let late = shown[i] - decoded[i] + delay
            if offsets.last?.1 == late { offsets[offsets.count - 1].0 += 1 } else { offsets.append((1, late)) }
        }
        var tables = box("stsd", join(be32(0), be32(1), format.entry(aspect: aspect)))
        tables.append(box("stts", join(be32(0), be32(spacing.count), pairs(spacing))))
        if offsets.contains(where: { $0.1 != 0 }) { tables.append(box("ctts", join(be32(0), be32(offsets.count), pairs(offsets)))) }
        let keys = track.samples.indices.filter { track.samples[$0].isKey }
        if keys.count < track.samples.count { tables.append(box("stss", join(be32(0), be32(keys.count), words(keys.map { UInt32($0 + 1) })))) }
        tables.append(box("stsc", join(be32(0), be32(1), be32(1), be32(1), be32(1))))
        tables.append(box("stsz", join(be32(0), be32(0), be32(track.samples.count), words(track.samples.map { UInt32(clamping: $0.size) }))))
        var places = [UInt64](repeating: 0, count: track.samples.count)
        for i in places.indices { places[i] = UInt64(place(track.samples[i].offset)).bigEndian }
        tables.append(box("co64", join(be32(0), be32(places.count), places.withUnsafeBytes { Data($0) })))

        let media = box("mdia", join(mediaHead, handler, box("minf", join(kindHead, place1, box("stbl", tables)))))
        return box("trak", join(head, box("edts", box("elst", join(be32(1 << 24), be32(wait > 0 ? 2 : 1), edits))), media))
    }

    private static let matrix = join(be32(0x10000), Data(count: 12), be32(0x10000), Data(count: 12), be32(0x4000_0000))

    /// Three letters in 15 bits.
    private static func language(_ code: String) -> Int {
        let letters = Array(code.prefix(3).lowercased().utf8)
        guard letters.count == 3, letters.allSatisfy({ (97...122).contains($0) }) else { return 0x55C4 }
        return letters.reduce(0) { $0 << 5 | Int($1 - 0x60) }
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }

    private static func words(_ values: [UInt32]) -> Data { values.map(\.bigEndian).withUnsafeBytes { Data($0) } }
    private static func pairs(_ values: [(Int, Int64)]) -> Data {
        words(values.flatMap { [UInt32(clamping: $0.0), UInt32(clamping: $0.1)] })
    }

    static func box(_ name: String, _ body: Data) -> Data { join(be32(body.count + 8), Data(name.utf8), body) }
    static func join(_ parts: Data...) -> Data {
        var whole = Data(capacity: parts.reduce(0) { $0 + $1.count })
        for part in parts { whole.append(part) }
        return whole
    }
    static func be16(_ v: Int) -> Data { Data([UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]) }
    static func be32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).bigEndian) { Data($0) } }
    static func be64(_ v: Int64) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
}

/// How one track's frames are described in an MP4 (its `stsd` entry).
private struct SampleFormat {
    private let track: MediaIndex.Track
    private var name = ""
    private var setup = Data()
    /// The track's units a second, for sound.
    private(set) var rate = 48000.0
    /// How long a frame of sound lasts, in those units.
    private(set) var frameLength: Int64 = 0

    init(_ track: MediaIndex.Track, file: FileWindow) throws {
        self.track = track
        guard let sample = track.samples.first, let first = file.data(sample.offset, min(64, sample.size)) else { throw MP4Writer.Failure.unreadable }
        if track.sampleRate >= 1 { rate = track.sampleRate }
        let box = MP4Writer.box
        switch track.codec {
        case .h264: (name, setup) = ("avc1", box("avcC", track.setup))
        case .hevc: (name, setup) = ("hvc1", box("hvcC", track.setup))
        case .av1: (name, setup) = ("av01", box("av1C", track.setup))
        case .vp9: (name, setup) = ("vp09", box("vpcC", Self.vp9(first, track: track)))
        case .aac:
            name = "mp4a"
            setup = Self.descriptor(0x40, track.setup)
            if let config = AACConfig(track.setup) { rate = config.rate }
            frameLength = 1024
        case .mp3:
            name = "mp4a"
            setup = Self.descriptor(0x6B, nil)
            if let header = MP3Header(first) { rate = header.rate; frameLength = header.samples }
        case .opus:
            // The same facts as the file's, in the other byte order.
            let h = [UInt8](track.setup)
            name = "Opus"
            setup = box("dOps", MP4Writer.join(Data([0, h[9], h[11], h[10], h[15], h[14], h[13], h[12], h[17], h[16]]), Data(h[18...])))
            rate = 48000
            frameLength = Self.opusLength(first)
        case .flac:
            name = "fLaC"
            setup = box("dfLa", MP4Writer.join(MP4Writer.be32(0), track.setup.dropFirst(4)))
            let info = [UInt8](track.setup.dropFirst(8))
            frameLength = Int64(info[2]) << 8 | Int64(info[3])
        case .ac3:
            var bits = BitReader(first)
            guard bits.read(16) == 0x0B77 else { throw MP4Writer.Failure.unreadable }
            _ = bits.read(16)
            let speed = bits.read(2), size = bits.read(6), version = bits.read(5), mode = bits.read(3), layout = bits.read(3)
            if layout & 1 == 1, layout != 1 { _ = bits.read(2) }
            if layout & 4 == 4 { _ = bits.read(2) }
            if layout == 2 { _ = bits.read(2) }
            let bass = bits.read(1)
            var packed = speed << 22 | version << 17 | mode << 14
            packed |= layout << 11 | bass << 10 | (size >> 1) << 5
            name = "ac-3"
            setup = box("dac3", Data(MP4Writer.be32(packed).suffix(3)))
            frameLength = 1536
        case .eac3:
            var bits = BitReader(first)
            guard bits.read(16) == 0x0B77 else { throw MP4Writer.Failure.unreadable }
            _ = bits.read(5)
            let words = bits.read(11) + 1
            let speed = bits.read(2)
            let blocks = speed == 3 ? { _ = bits.read(2); return 6 }() : [1, 2, 3, 6][bits.read(2)]
            let layout = bits.read(3), bass = bits.read(1), version = bits.read(5)
            let kilobits = min(8191, Int(Double(words * 16) * rate / Double(blocks * 256) / 1000))
            name = "ec-3"
            setup = box("dec3", MP4Writer.join(MP4Writer.be16(kilobits << 3), Data([UInt8(speed << 6 | version << 1), UInt8(layout << 1 | bass), 0])))
            frameLength = Int64(blocks * 256)
        case .vp8, .vorbis, .other: throw MP4Writer.Failure.nothingToPlay
        }
    }

    func entry(aspect: (Int, Int)) -> Data {
        let start = MP4Writer.join(Data(count: 6), MP4Writer.be16(1))
        guard track.kind == .video else {
            let whole = rate < 65536 ? Int(rate) << 16 : 0
            return MP4Writer.box(name, MP4Writer.join(
                start, Data(count: 8), MP4Writer.be16(track.channels), MP4Writer.be16(16), Data(count: 4), MP4Writer.be32(whole), setup
            ))
        }
        var extra = setup
        if let c = track.colour {
            extra.append(MP4Writer.box("colr", MP4Writer.join(
                Data("nclx".utf8), MP4Writer.be16(c.primaries), MP4Writer.be16(c.transfer), MP4Writer.be16(c.matrix), Data([c.full ? 0x80 : 0])
            )))
        }
        if aspect != (1, 1) { extra.append(MP4Writer.box("pasp", MP4Writer.join(MP4Writer.be32(aspect.0), MP4Writer.be32(aspect.1)))) }
        return MP4Writer.box(name, MP4Writer.join(
            start, Data(count: 16), MP4Writer.be16(track.width), MP4Writer.be16(track.height), MP4Writer.be32(0x480000), MP4Writer.be32(0x480000),
            MP4Writer.be32(0), MP4Writer.be16(1), Data(count: 32), MP4Writer.be16(24), MP4Writer.be16(-1), extra
        ))
    }

    private static func descriptor(_ kind: UInt8, _ setup: Data?) -> Data {
        func part(_ tag: UInt8, _ body: Data) -> Data {
            var head: [UInt8] = [tag]
            for shift in [21, 14, 7] { head.append(0x80 | UInt8(body.count >> shift & 127)) }
            head.append(UInt8(body.count & 127))
            return Data(head) + body
        }
        let decoder = MP4Writer.join(Data([kind, 0x15]), Data(count: 11), setup.map { part(5, $0) } ?? Data())
        return MP4Writer.box("esds", MP4Writer.join(MP4Writer.be32(0), part(3, MP4Writer.join(Data([0, 1, 0]), part(4, decoder), part(6, Data([2]))))))
    }

    /// `vpcC`, from the first frame's own header.
    private static func vp9(_ frame: Data, track: MediaIndex.Track) -> Data {
        var bits = BitReader(frame)
        _ = bits.read(2)
        let low = bits.read(1), high = bits.read(1)
        let profile = high << 1 | low
        if profile == 3 { _ = bits.read(1) }
        _ = bits.read(1)
        let isInter = bits.flag()
        _ = bits.read(2)
        var depth = 8, sampling = 1
        if !isInter, bits.read(24) == 0x498342 {
            if profile >= 2 { depth = bits.flag() ? 12 : 10 }
            let space = bits.read(3)
            if space != 7 {
                _ = bits.read(1)
                if profile & 1 == 1 { sampling = [3, 4, 2, 1][bits.read(2)]; if sampling == 4 { sampling = 1 } }
            } else { sampling = 3 }
        }
        let c = track.colour ?? (2, 2, 2, false)
        // The level by the picture's size: decoders only use it to refuse what they can't manage.
        let pixels = track.width * track.height
        let level = pixels <= 552_960 ? 30 : pixels <= 983_040 ? 31 : pixels <= 2_228_224 ? 41 : pixels <= 8_912_896 ? 51 : 61
        let shape = depth << 4 | sampling << 1 | (c.full ? 1 : 0)
        let facts = [profile, level, shape, c.primaries, c.transfer, c.matrix]
        return Data([1, 0, 0, 0] + facts.map { UInt8(clamping: $0) } + [0, 0])
    }

    private static func opusLength(_ packet: Data) -> Int64 {
        guard let first = packet.first else { return 960 }
        let config = Int(first >> 3)
        let one: Int64 = config < 12 ? [480, 960, 1920, 2880][config & 3] : config < 16 ? [480, 960][config & 1] : [120, 240, 480, 960][config & 3]
        switch first & 3 {
        case 0: return one
        case 3: return packet.count > 1 ? one * Int64(packet[packet.startIndex + 1] & 63) : one
        default: return one * 2
        }
    }
}
