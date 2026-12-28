import Foundation

/// Where every frame of a video file is, as read by `MatroskaReader` or `FLVReader`.
///
/// macOS can decode what is in most MKV, WebM and FLV files (H.264, HEVC, VP9, AV1, AAC, AC-3,
/// Opus…) but can't open the files themselves, or reads a whole WebM into memory. Their frames are
/// stored just as an MP4 stores them, so `MP4Writer` makes an MP4 header that points into the
/// original file's bytes, and WebKit plays that: nothing is converted or copied.
struct MediaIndex {
    struct Sample: Equatable {
        /// Where the frame's bytes are in the file.
        var offset: Int64
        var size: Int
        /// When it shows, in `Track.timescale` units.
        var time: Int64
        var isKey: Bool
    }

    struct Track {
        enum Kind { case video, audio }
        var number: Int
        var kind: Kind
        var codec: Codec
        /// The container's own name for the codec, for a message when macOS can't play it.
        var codecName: String
        var setup = Data()
        var language = ""
        var name = ""
        var isDefault = true
        var width = 0, height = 0
        /// The shape to show the picture in, when its pixels aren't square.
        var displayWidth = 0, displayHeight = 0
        var sampleRate = 0.0
        var channels = 2
        /// Primaries, transfer function, matrix (as in H.273) and whether it's full range.
        var colour: (primaries: Int, transfer: Int, matrix: Int, full: Bool)?
        /// The track's entry as it is in the file (Matroska), to write into a clip.
        var entry = Data()
        /// The length of a frame, where the file says.
        var frameDuration: Int64 = 0
        /// In the order they are decoded.
        var samples: [Sample] = []
    }

    enum Codec: Equatable {
        case h264, hevc, vp9, av1, aac, ac3, eac3, opus, flac, mp3
        /// Played by WebKit only in a WebM.
        case vp8, vorbis
        case other

        var fitsMP4: Bool {
            switch self {
            case .vp8, .vorbis, .other: false
            default: true
            }
        }
    }

    /// A line of a subtitle track.
    struct Cue: Equatable { var start: Double, end: Double, text: String }
    struct Subtitles { var language: String, name: String, isDefault: Bool, cues: [Cue] }

    enum Failure: Error, Equatable { case notThisFormat, damaged, cancelled }

    /// In seconds. Longer than any video: a damaged file can say anything, and the sums done with
    /// its times must not overflow. (Swift stops the whole app when one does.)
    static let longest = 4_000_000.0

    /// `value * by / over`, whatever is in between. A file may count in nanoseconds.
    static func scaled(_ value: Int64, by: Int64, over: Int64) -> Int64 {
        over.dividingFullWidth(value.multipliedFullWidth(by: by)).quotient
    }

    /// Units a second for every sample's `time`.
    var timescale: Int64 = 1000
    /// In seconds.
    var duration = 0.0
    var tracks: [Track] = []
    var subtitles: [Subtitles] = []

    var video: Track? { tracks.first { $0.kind == .video && !$0.samples.isEmpty } }
    var playableAudio: [Track] { tracks.filter { $0.kind == .audio && $0.codec.fitsMP4 && !$0.samples.isEmpty } }

    /// Whether it only fits in a WebM: VP8, or VP9 / AV1 whose sound is in Vorbis. WebKit's own
    /// WebM player has those.
    var needsWebM: Bool {
        guard let video else { return false }
        if video.codec == .vp8 { return true }
        return [.vp9, .av1].contains(video.codec) && playableAudio.isEmpty && tracks.contains { $0.codec == .vorbis }
    }

    /// The same with a length that can be right, no frames further on than that, and the first at zero: a recording's times may count from when it was
    /// switched on, hours before. One that WebKit reads for itself keeps the times it has.
    func tidied() -> MediaIndex {
        var index = self
        index.duration = duration.isFinite ? min(max(0, duration), Self.longest) : 0
        let starts = ([video].compactMap { $0 } + playableAudio).compactMap { $0.samples.map(\.time).min() }
        guard !needsWebM, let first = starts.min() else { return index }
        let seconds = Double(first) / Double(timescale), last = Int64(Self.longest) * timescale
        for t in index.tracks.indices {
            if first != 0 { for i in index.tracks[t].samples.indices { index.tracks[t].samples[i].time -= first } }
            index.tracks[t].samples.removeAll { !(0...last).contains($0.time) }
        }
        for t in index.subtitles.indices {
            for i in index.subtitles[t].cues.indices {
                index.subtitles[t].cues[i].start -= seconds
                index.subtitles[t].cues[i].end -= seconds
            }
        }
        index.duration = duration.isFinite ? min(max(0, duration - seconds), Self.longest) : 0
        return index
    }

    /// Frames a second, to the usual rates.
    var frameRate: Double? {
        guard let video, video.samples.count > 1 else { return nil }
        let times = video.samples.map(\.time)
        guard let first = times.min(), let last = times.max(), last > first else { return nil }
        return Self.tidyRate(Double(times.count - 1) * Double(timescale) / Double(last - first))
    }

    static func tidyRate(_ rate: Double) -> Double? {
        guard rate.isFinite, rate > 0, rate < 1000 else { return nil }
        let usual = [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 48, 50, 60000.0 / 1001, 60, 120]
        return usual.min { abs($0 - rate) < abs($1 - rate) }.flatMap { abs($0 - rate) / rate < 0.0006 ? $0 : nil } ?? rate
    }
}

/// Reads a file a window at a time. Not mapped into memory: a disk unplugged under a mapped file
/// would take the whole app down.
final class FileWindow {
    let size: Int64
    private let descriptor: Int32
    private var buffer = [UInt8](repeating: 0, count: 1 << 16)
    private var start: Int64 = 0
    private var count = 0

    init(_ url: URL) throws {
        descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(descriptor)
            throw POSIXError(.EINVAL)
        }
        size = info.st_size
    }

    deinit { Darwin.close(descriptor) }

    func byte(_ at: Int64) -> UInt8? {
        if at < start || at >= start + Int64(count) {
            guard at >= 0, at < size else { return nil }
            start = at
            count = max(0, buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, at) })
            guard count > 0 else { return nil }
        }
        return buffer[Int(at - start)]
    }

    func data(_ at: Int64, _ length: Int) -> Data? {
        guard length >= 0, at >= 0, at + Int64(length) <= size else { return nil }
        var data = Data(count: length)
        var done = 0
        while done < length {
            let n = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress! + done, length - done, at + Int64(done)) }
            guard n > 0 else { return nil }
            done += n
        }
        return data
    }

    func uint(_ at: Int64, _ length: Int) -> UInt64? {
        var value: UInt64 = 0
        for i in 0..<Int64(length) {
            guard let b = byte(at + i) else { return nil }
            value = value << 8 | UInt64(b)
        }
        return value
    }
}
