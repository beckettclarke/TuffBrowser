import Foundation

/// Finds the frames in a Flash video (`.flv`) that holds H.264 with AAC or MP3, as nearly all of
/// the later ones do. The codecs Flash used before those have no decoder on macOS.
enum FLVReader {
    static func read(_ url: URL, isCancelled: () -> Bool = { false }) throws -> MediaIndex {
        let file = try FileWindow(url)
        guard file.uint(0, 3) == 0x464C56, let headerLength = file.uint(5, 4) else { throw MediaIndex.Failure.notThisFormat }
        var index = MediaIndex()
        var video = MediaIndex.Track(number: 1, kind: .video, codec: .other, codecName: "")
        var audio = MediaIndex.Track(number: 2, kind: .audio, codec: .other, codecName: "")
        var last: Int64 = 0
        var at = Int64(headerLength) + 4
        var tags = 0
        while let type = file.byte(at), let length = file.uint(at + 1, 3), let low = file.uint(at + 4, 3), let high = file.byte(at + 7) {
            tags += 1
            if tags % 4096 == 0, isCancelled() { throw MediaIndex.Failure.cancelled }
            let time = Int64(low) | Int64(high) << 24
            let body = at + 11
            let end = body + Int64(length)
            guard end <= file.size else { break }
            at = end + 4
            guard length > 1, let first = file.byte(body) else { continue }
            if type == 9 {
                let codec = first & 15
                guard codec == 7, length > 5, let kind = file.byte(body + 1), let raw = file.uint(body + 2, 3) else {
                    video.codecName = [2: "Sorenson H.263", 3: "Screen Video", 4: "VP6", 5: "VP6", 12: "HEVC"][codec] ?? "Flash video"
                    continue
                }
                let shift = Int64(Int32(bitPattern: UInt32(raw) << 8) >> 8)
                if kind == 0 {
                    video.codec = .h264
                    video.codecName = "H.264"
                    if video.setup.isEmpty { video.setup = file.data(body + 5, Int(length) - 5) ?? Data() }
                } else if kind == 1 {
                    video.samples.append(.init(offset: body + 5, size: Int(length) - 5, time: time + shift, isKey: first >> 4 == 1))
                    last = max(last, time + shift)
                }
            } else if type == 8 {
                switch first >> 4 {
                case 10:
                    guard length > 2, let kind = file.byte(body + 1) else { continue }
                    audio.codec = .aac
                    if kind == 0 {
                        if audio.setup.isEmpty { audio.setup = file.data(body + 2, Int(length) - 2) ?? Data() }
                    } else {
                        audio.samples.append(.init(offset: body + 2, size: Int(length) - 2, time: time, isKey: true))
                    }
                case 2:
                    audio.codec = .mp3
                    audio.samples.append(.init(offset: body + 1, size: Int(length) - 1, time: time, isKey: true))
                default: audio.codecName = "Flash audio"
                }
                last = max(last, time)
            }
        }
        if video.codec == .h264, let size = H264Size.of(avcC: video.setup) { (video.width, video.height) = size }
        if audio.codec == .aac, let config = AACConfig(audio.setup) { (audio.sampleRate, audio.channels) = (config.rate, config.channels) }
        if audio.codec == .mp3, let first = audio.samples.first, let head = file.data(first.offset, min(4, first.size)), let info = MP3Header(head) {
            (audio.sampleRate, audio.channels) = (info.rate, info.channels)
        }
        index.duration = Double(last) / 1000
        index.tracks = (video.samples.isEmpty && video.codecName.isEmpty ? [] : [video]) + (audio.samples.isEmpty ? [] : [audio])
        guard !index.tracks.isEmpty else { throw MediaIndex.Failure.damaged }
        // The last picture stays up for as long as the others.
        if let rate = index.frameRate, let shown = video.samples.map(\.time).max() { index.duration = max(index.duration, Double(shown) / 1000 + 1 / rate) }
        return index.tidied()
    }
}
