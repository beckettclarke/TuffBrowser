import Foundation

/// Cuts a part out of a WebM whose frames an MP4 can't hold (VP8, or sound in Vorbis), into
/// another WebM. A WebM can't be told to start part-way, so the cut starts on a key frame.
enum WebMWriter {
    static func clip(_ index: MediaIndex, span: ClosedRange<Double>, file: FileWindow, to url: URL, isCancelled: () -> Bool = { false }) throws {
        guard var video = index.video else { throw MP4Writer.Failure.nothingToPlay }
        video.samples = MP4Writer.cut(video.samples, span: span, timescale: index.timescale)
        guard let origin = video.samples.first?.time else { throw MP4Writer.Failure.nothingToPlay }
        var chosen = [video]
        let start = Double(origin) / Double(index.timescale)
        for var track in index.tracks where track.kind == .audio {
            track.samples = MP4Writer.cut(track.samples, span: start...max(start, span.upperBound), timescale: index.timescale).filter { $0.time >= origin }
            if !track.samples.isEmpty { chosen.append(track) }
        }
        guard chosen.allSatisfy({ (1..<127).contains($0.number) }) else { throw MP4Writer.Failure.unreadable }
        let owner = Dictionary(chosen.flatMap { track in track.samples.map { ($0.offset, track) } }, uniquingKeysWith: { a, _ in a })

        // A cluster starts at each key frame, and before its times would run past 16 bits.
        var clusters: [(time: Int64, isKey: Bool, samples: [MediaIndex.Sample])] = []
        for sample in MP4Writer.interleaved(chosen) {
            let time = sample.time - origin
            let isKey = sample.isKey && owner[sample.offset]?.kind == .video
            if clusters.isEmpty || isKey || time - clusters[clusters.count - 1].time > 30_000 { clusters.append((max(0, time), isKey, [])) }
            clusters[clusters.count - 1].samples.append(sample)
        }

        let ticks = Double((video.samples.map(\.time).max() ?? origin) - origin + index.timescale / 30)
        let head = element(0x1A45DFA3, MP4Writer.join(
            element(0x4286, [1]), element(0x42F7, [1]), element(0x42F2, [4]), element(0x42F3, [8]),
            element(0x4282, Data("webm".utf8)), element(0x4287, [4]), element(0x4285, [2])
        ))
        let info = element(0x1549A966, MP4Writer.join(
            element(0x2AD7B1, bytes(UInt64(1_000_000_000 / index.timescale))), element(0x4489, bytes(ticks.bitPattern)),
            element(0x4D80, Data("Tuff".utf8)), element(0x5741, Data("Tuff".utf8))
        ))
        let tracks = element(0x1654AE6B, chosen.reduce(Data()) { $0 + element(0xAE, $1.entry) })

        func clusterSize(_ c: (time: Int64, isKey: Bool, samples: [MediaIndex.Sample])) -> Int {
            // The cluster's time (17 bytes), then each frame with 13 bytes in front.
            17 + c.samples.reduce(0) { $0 + 13 + $1.size }
        }
        func cues(_ positions: [Int]) -> Data {
            element(0x1C53BB6B, zip(clusters, positions).filter(\.0.isKey).reduce(Data()) { data, pair in
                let place = MP4Writer.join(element(0xF7, bytes(UInt64(video.number))), element(0xF1, bytes(UInt64(pair.1))))
                return data + element(0xBB, MP4Writer.join(element(0xB3, bytes(UInt64(pair.0.time))), element(0xB7, place)))
            })
        }
        var positions = [Int](repeating: 0, count: clusters.count)
        var at = info.count + tracks.count + cues(positions).count
        for (i, cluster) in clusters.enumerated() { positions[i] = at; at += 12 + clusterSize(cluster) }

        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw MP4Writer.Failure.unreadable }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        try out.write(contentsOf: MP4Writer.join(head, be(0x18538067, 4), length(at), info, tracks, cues(positions)))
        for cluster in clusters {
            if isCancelled() { throw MediaIndex.Failure.cancelled }
            var data = MP4Writer.join(be(0x1F43B675, 4), length(clusterSize(cluster)), element(0xE7, bytes(UInt64(cluster.time))))
            for sample in cluster.samples {
                guard let owner = owner[sample.offset], let frame = file.data(sample.offset, sample.size) else { throw MP4Writer.Failure.unreadable }
                let relative = Int16(clamping: sample.time - origin - cluster.time)
                data.append(MP4Writer.join(Data([0xA3]), length(sample.size + 4), Data([0x80 | UInt8(owner.number)]),
                                           be(UInt64(UInt16(bitPattern: relative)), 2), Data([sample.isKey ? 0x80 : 0]), frame))
            }
            try out.write(contentsOf: data)
        }
    }

    /// Always eight bytes, so an element's length doesn't depend on its value.
    private static func bytes(_ value: UInt64) -> Data { be(value, 8) }
    private static func be(_ value: UInt64, _ count: Int) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0.suffix(count)) } }
    private static func length(_ count: Int) -> Data { be(0x0100_0000_0000_0000 | UInt64(count), 8) }
    private static func element(_ id: UInt64, _ body: [UInt8]) -> Data { element(id, Data(body)) }
    private static func element(_ id: UInt64, _ body: Data) -> Data {
        let idLength = id > 0xFFFFFF ? 4 : id > 0xFFFF ? 3 : id > 0xFF ? 2 : 1
        return MP4Writer.join(be(id, idLength), length(body.count), body)
    }
}
