import Foundation

/// Reads a codec's own headers a bit at a time.
struct BitReader {
    private let bytes: [UInt8]
    private var position = 0
    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func read(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<count {
            let byte = position >> 3
            value = value << 1 | (byte < bytes.count ? Int(bytes[byte] >> (7 - UInt8(position & 7))) & 1 : 0)
            position += 1
        }
        return value
    }

    mutating func flag() -> Bool { read(1) == 1 }

    /// An unsigned Exp-Golomb number.
    mutating func golomb() -> Int {
        var zeros = 0
        while zeros < 31, position < bytes.count * 8, !flag() { zeros += 1 }
        return (1 << zeros) - 1 + read(zeros)
    }

    mutating func signedGolomb() -> Int {
        let value = golomb()
        return value & 1 == 1 ? (value + 1) / 2 : -value / 2
    }
}

/// The sample rate and channels in an AAC track's setup.
struct AACConfig {
    var rate: Double
    var channels: Int
    static let rates = [96000.0, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    init?(_ data: Data) {
        guard data.count >= 2 else { return nil }
        var bits = BitReader(data)
        if bits.read(5) == 31 { _ = bits.read(6) }
        let index = bits.read(4)
        if index == 15 { rate = Double(bits.read(24)) } else if index < Self.rates.count { rate = Self.rates[index] } else { return nil }
        channels = [0, 1, 2, 3, 4, 5, 6, 8][min(7, bits.read(4))]
        if channels == 0 { channels = 2 }
        guard rate > 0 else { return nil }
    }
}

struct MP3Header {
    var rate: Double
    var channels: Int
    var samples: Int64

    init?(_ data: Data) {
        guard data.count >= 4 else { return nil }
        var bits = BitReader(data)
        guard bits.read(11) == 0x7FF else { return nil }
        let version = bits.read(2)
        _ = bits.read(7)
        let index = bits.read(2)
        guard version != 1, index != 3 else { return nil }
        _ = bits.read(2)
        let base = [44100.0, 48000, 32000][index]
        rate = version == 3 ? base : version == 2 ? base / 2 : base / 4
        channels = bits.read(2) == 3 ? 1 : 2
        samples = version == 3 ? 1152 : 576
    }
}

/// The picture's size from H.264's own headers, for a container that doesn't say.
enum H264Size {
    static func of(avcC: Data) -> (Int, Int)? {
        let bytes = [UInt8](avcC)
        guard bytes.count > 9, bytes[5] & 31 > 0 else { return nil }
        let length = Int(bytes[6]) << 8 | Int(bytes[7])
        guard length > 4, bytes.count >= 8 + length else { return nil }
        // Without the zeros H.264 adds to keep start codes out.
        var unit: [UInt8] = []
        for byte in bytes[9..<(8 + length)] {
            if byte == 3, unit.count >= 2, unit.suffix(2) == [0, 0] { continue }
            unit.append(byte)
        }
        var bits = BitReader(Data(unit))
        let profile = bits.read(8)
        _ = bits.read(16)
        _ = bits.golomb()
        var chroma = 1
        if [100, 110, 122, 244, 44, 83, 86, 118, 128].contains(profile) {
            chroma = bits.golomb()
            if chroma == 3 { _ = bits.flag() }
            _ = bits.golomb(); _ = bits.golomb(); _ = bits.flag()
            if bits.flag() {
                for i in 0..<(chroma == 3 ? 12 : 8) where bits.flag() {
                    var last = 8, next = 8
                    for _ in 0..<(i < 6 ? 16 : 64) {
                        if next != 0 { next = (last + bits.signedGolomb() + 256) % 256 }
                        last = next == 0 ? last : next
                    }
                }
            }
        }
        _ = bits.golomb()
        let order = bits.golomb()
        if order == 0 { _ = bits.golomb() } else if order == 1 {
            _ = bits.flag(); _ = bits.signedGolomb(); _ = bits.signedGolomb()
            let count = bits.golomb()
            guard count < 256 else { return nil }
            for _ in 0..<count { _ = bits.signedGolomb() }
        }
        _ = bits.golomb(); _ = bits.flag()
        let across = bits.golomb() + 1
        let down = bits.golomb() + 1
        let framesOnly = bits.flag()
        if !framesOnly { _ = bits.flag() }
        _ = bits.flag()
        var width = across * 16
        var height = down * 16 * (framesOnly ? 1 : 2)
        if bits.flag() {
            let crop = (bits.golomb(), bits.golomb(), bits.golomb(), bits.golomb())
            width -= (crop.0 + crop.1) * (chroma == 1 || chroma == 2 ? 2 : 1)
            height -= (crop.2 + crop.3) * (chroma == 1 ? 2 : 1) * (framesOnly ? 1 : 2)
        }
        return width > 0 && height > 0 && width <= 16384 && height <= 16384 ? (width, height) : nil
    }
}
