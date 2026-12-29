import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A format "Download Image ›" in Tuff's right-click menu can save an image as.
enum ImageFormat: String, CaseIterable {
    case jpeg, png, webp, gif

    var title: String {
        switch self {
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .webp: "WEBP"
        case .gif: "GIF"
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .webp: "webp"
        case .gif: "gif"
        }
    }

    var type: UTType {
        switch self {
        case .jpeg: .jpeg
        case .png: .png
        case .webp: .webP
        case .gif: .gif
        }
    }

    /// The format of an ImageIO type identifier ("public.jpeg"), if it's one of these.
    init?(typeIdentifier: String) {
        guard let type = UTType(typeIdentifier),
              let format = Self.allCases.first(where: { type.conforms(to: $0.type) }) else { return nil }
        self = format
    }
}

/// Saves a downloaded image in another format.
enum ImageConversion {
    /// The image at `source` encoded as `format`, or nil when it couldn't be read or written, or
    /// is in that format already. Slow for a big image: run it off the main thread.
    static func encodedFile(_ source: URL, as format: ImageFormat) -> Data? {
        guard let data = try? Data(contentsOf: source) else { return nil }
        let imageSource = CGImageSourceCreateWithData(data as CFData, nil)
        if let imageSource, let type = CGImageSourceGetType(imageSource) as String?, ImageFormat(typeIdentifier: type) == format {
            return nil
        }
        return encode(imageSource, data: data, as: format)
    }

    /// Writes `encoded` beside `source` under the same name with `format`'s extension, and
    /// removes `source`. Returns the new file, or nil (leaving `source` as it was).
    static func replace(_ source: URL, with encoded: Data, as format: ImageFormat) -> URL? {
        let base = source.deletingPathExtension().appendingPathExtension(format.fileExtension)
        let destination = base == source ? source : DownloadManager.uniqueDestination(at: base)
        do {
            try encoded.write(to: destination, options: .atomic)
            if destination != source { try? FileManager.default.removeItem(at: source) }
            return destination
        } catch {
            return nil
        }
    }

    static func encode(_ source: CGImageSource?, data: Data?, as format: ImageFormat) -> Data? {
        // ImageIO reads what browsers show bar SVG, which NSImage draws.
        let frames = source.map { frames(of: $0, animated: format == .gif) } ?? []
        guard let first = frames.first?.image ?? data.flatMap(NSImage.init(data:)).flatMap(rasterize) else { return nil }
        switch format {
        case .webp:
            return WebPLosslessEncoder.encode(first)
        case .jpeg:
            // No transparency in a JPEG: what showed through goes white, as on a page.
            guard let flat = flattened(first) else { return nil }
            return write([(flat, nil)], as: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.92])
        case .png:
            return write([(first, nil)], as: .png)
        case .gif:
            // An animation stays one.
            let animated = frames.count > 1 ? frames.map { ($0.image, $0.delay) } : [(first, nil)]
            let loop = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            return write(animated, as: .gif, properties: animated.count > 1 ? loop : [:])
        }
    }

    private static func frames(of source: CGImageSource, animated: Bool) -> [(image: CGImage, delay: Double?)] {
        var frames: [(CGImage, Double?)] = []
        for index in 0..<CGImageSourceGetCount(source) {
            guard let stored = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            // The pixels as stored, turned the way the photo's EXIF orientation says (most
            // portrait phone photos are stored sideways); the file written carries no orientation.
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            guard let image = oriented(stored, orientation) else { continue }
            if !animated { return [(image, nil)] }
            let delay = [kCGImagePropertyGIFDictionary, kCGImagePropertyWebPDictionary, kCGImagePropertyPNGDictionary,
                         kCGImagePropertyHEICSDictionary]
                .lazy.compactMap { properties?[$0] as? [CFString: Any] }
                .compactMap { ($0[kCGImagePropertyGIFUnclampedDelayTime] ?? $0[kCGImagePropertyGIFDelayTime]
                    ?? $0[kCGImagePropertyWebPUnclampedDelayTime] ?? $0[kCGImagePropertyWebPDelayTime]
                    ?? $0[kCGImagePropertyAPNGUnclampedDelayTime] ?? $0[kCGImagePropertyAPNGDelayTime]
                    ?? $0[kCGImagePropertyHEICSUnclampedDelayTime] ?? $0[kCGImagePropertyHEICSDelayTime]) as? Double }
                .first
            frames.append((image, delay))
        }
        return frames
    }

    /// `image` drawn upright for an EXIF orientation (1–8, mirrored ones too), at full size, in
    /// its own colour space and depth where a bitmap can be drawn in them (wide colour stays wide).
    static func oriented(_ image: CGImage, _ orientation: Int) -> CGImage? {
        guard (2...8).contains(orientation) else { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let swaps = orientation >= 5
        let width = swaps ? image.height : image.width, height = swaps ? image.width : image.height
        // In Core Graphics' bottom-up space: where the stored image's corners go.
        var transform = CGAffineTransform.identity
        switch orientation {
        case 2: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        default: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        }
        guard let context = drawingContext(like: image, width: width, height: height) else { return nil }
        context.interpolationQuality = .none
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    /// A bitmap to draw `image` into without losing colour: its own colour space and depth when
    /// Core Graphics can draw in them, else extended sRGB (16-bit) or sRGB.
    private static func drawingContext(like image: CGImage, width: Int, height: Int) -> CGContext? {
        let deep = image.bitsPerComponent > 8
        let float = image.bitmapInfo.contains(.floatComponents)
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        func make(_ space: CGColorSpace) -> CGContext? {
            let gray = space.model == .monochrome
            // Gray bitmaps can't hold alpha.
            if gray && hasAlpha { return nil }
            let alpha: CGImageAlphaInfo = gray ? .none : hasAlpha ? .premultipliedLast : .noneSkipLast
            let bits = float ? 32 : deep ? 16 : 8
            let info = alpha.rawValue | (float ? CGBitmapInfo.floatComponents.rawValue : 0)
            return CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info)
        }
        if let space = image.colorSpace, space.model == .rgb || space.model == .monochrome, let context = make(space) { return context }
        if deep || float, let context = make(CGColorSpace(name: CGColorSpace.extendedSRGB)!) { return context }
        return make(CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    private static func write(_ frames: [(CGImage, Double?)], as format: ImageFormat, properties: [CFString: Any] = [:]) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, format.type.identifier as CFString, frames.count, nil) else { return nil }
        CGImageDestinationSetProperties(destination, properties as CFDictionary)
        for (image, delay) in frames {
            var frameProperties = properties
            if let delay, format == .gif {
                frameProperties[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: delay]
            }
            CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
        }
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func rasterize(_ image: NSImage) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private static func flattened(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(.white)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage()
    }
}

// MARK: - WebP

/// A lossless WebP (VP8L) encoder: macOS reads WebP but has no encoder for it. Subtract-green
/// and per-block predictor transforms, runs copied from the pixel to the left or above, then a
/// Huffman code per channel; no colour cache or long-range matches, so files run larger than
/// libwebp's, but every decoder reads them exactly.
enum WebPLosslessEncoder {
    /// Images bigger than this either way can't be VP8L.
    static let maxSide = 16384

    static func encode(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= maxSide, height <= maxSide,
              var argb = pixels(of: image) else { return nil }
        let hasAlpha = argb.contains { $0 >> 24 != 0xff }

        var writer = BitWriter()
        writer.write(0x2f, 8)
        writer.write(UInt32(width - 1), 14)
        writer.write(UInt32(height - 1), 14)
        writer.write(hasAlpha ? 1 : 0, 1)
        writer.write(0, 3)

        // Subtract green, then predict; written in that order, so a decoder undoes them backwards.
        for i in argb.indices {
            let p = argb[i]
            let green = (p >> 8) & 0xff
            let red = (((p >> 16) & 0xff) &- green) & 0xff
            let blue = ((p & 0xff) &- green) & 0xff
            argb[i] = (p & 0xff00ff00) | (red << 16) | blue
        }
        writer.write(1, 1)
        writer.write(2, 2)

        let blockBits = 4
        let (residuals, modes) = predict(argb, width: width, height: height, blockBits: blockBits)
        writer.write(1, 1)
        writer.write(0, 2)
        writer.write(UInt32(blockBits - 2), 3)
        writeImage(modes, width: (width + (1 << blockBits) - 1) >> blockBits, into: &writer, isMain: false)
        writer.write(0, 1)

        writeImage(residuals, width: width, into: &writer, isMain: true)
        writer.flush()

        var chunk = Data(writer.bytes)
        let chunkSize = chunk.count
        if chunkSize % 2 == 1 { chunk.append(0) }
        var file = Data("RIFF".utf8)
        file.append(littleEndian: UInt32(4 + 8 + chunk.count))
        file.append(contentsOf: Array("WEBPVP8L".utf8))
        file.append(littleEndian: UInt32(chunkSize))
        file.append(chunk)
        return file
    }

    /// The image as unpremultiplied ARGB, row by row from the top.
    static func pixels(of image: CGImage) -> [UInt32]? {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var argb = [UInt32](repeating: 0, count: width * height)
        for i in argb.indices {
            let a = UInt32(rgba[i * 4 + 3])
            var r = UInt32(rgba[i * 4]), g = UInt32(rgba[i * 4 + 1]), b = UInt32(rgba[i * 4 + 2])
            if a == 0 {
                r = 0; g = 0; b = 0
            } else if a < 255 {
                r = min(255, (r * 255 + a / 2) / a)
                g = min(255, (g * 255 + a / 2) / a)
                b = min(255, (b * 255 + a / 2) / a)
            }
            argb[i] = a << 24 | r << 16 | g << 8 | b
        }
        return argb
    }

    // MARK: Predictor

    /// The predictors tried for each block (VP8L's numbering).
    static let candidateModes: [UInt32] = [1, 2, 7, 11, 12]

    static func predict(_ argb: [UInt32], width: Int, height: Int, blockBits: Int) -> (residuals: [UInt32], modes: [UInt32]) {
        let blocksWide = (width + (1 << blockBits) - 1) >> blockBits
        let blocksHigh = (height + (1 << blockBits) - 1) >> blockBits
        var modes = [UInt32](repeating: 0, count: blocksWide * blocksHigh)
        var residuals = [UInt32](repeating: 0, count: argb.count)
        argb.withUnsafeBufferPointer { pixels in
            for by in 0..<blocksHigh {
                for bx in 0..<blocksWide {
                    let x0 = bx << blockBits, y0 = by << blockBits
                    let x1 = min(width, x0 + (1 << blockBits)), y1 = min(height, y0 + (1 << blockBits))
                    var best = candidateModes[0], bestCost = Int.max
                    for mode in candidateModes {
                        var cost = 0
                        for y in y0..<y1 {
                            for x in x0..<x1 {
                                cost += magnitude(subtract(pixels[y * width + x], prediction(pixels, x, y, width, mode)))
                            }
                            if cost >= bestCost { break }
                        }
                        if cost < bestCost { bestCost = cost; best = mode }
                    }
                    modes[by * blocksWide + bx] = best << 8
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            residuals[y * width + x] = subtract(pixels[y * width + x], prediction(pixels, x, y, width, best))
                        }
                    }
                }
            }
        }
        return (residuals, modes)
    }

    @inline(__always)
    static func prediction(_ p: UnsafeBufferPointer<UInt32>, _ x: Int, _ y: Int, _ width: Int, _ mode: UInt32) -> UInt32 {
        if y == 0 { return x == 0 ? 0xff00_0000 : p[x - 1] }
        if x == 0 { return p[(y - 1) * width] }
        let left = p[y * width + x - 1], top = p[(y - 1) * width + x], topLeft = p[(y - 1) * width + x - 1]
        switch mode {
        case 1: return left
        case 2: return top
        case 7: return average(left, top)
        case 11: return select(left, top, topLeft)
        default: return clampAddSubtract(left, top, topLeft)
        }
    }

    @inline(__always) static func channel(_ p: UInt32, _ shift: UInt32) -> Int { Int((p >> shift) & 0xff) }

    @inline(__always)
    static func average(_ a: UInt32, _ b: UInt32) -> UInt32 { (((a ^ b) & 0xfefe_fefe) >> 1) &+ (a & b) }

    @inline(__always)
    static func select(_ left: UInt32, _ top: UInt32, _ topLeft: UInt32) -> UInt32 {
        var toLeft = 0, toTop = 0
        for shift: UInt32 in [24, 16, 8, 0] {
            let estimate = channel(left, shift) + channel(top, shift) - channel(topLeft, shift)
            toLeft += abs(estimate - channel(left, shift))
            toTop += abs(estimate - channel(top, shift))
        }
        return toLeft < toTop ? left : top
    }

    @inline(__always)
    static func clampAddSubtract(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt32 {
        var result: UInt32 = 0
        for shift: UInt32 in [24, 16, 8, 0] {
            let value = min(255, max(0, channel(a, shift) + channel(b, shift) - channel(c, shift)))
            result |= UInt32(value) << shift
        }
        return result
    }

    @inline(__always)
    static func subtract(_ a: UInt32, _ b: UInt32) -> UInt32 {
        let alphaGreen = (0x00ff_00ff &+ (a & 0xff00_ff00) &- (b & 0xff00_ff00)) & 0xff00_ff00
        let redBlue = (0xff00_ff00 &+ (a & 0x00ff_00ff) &- (b & 0x00ff_00ff)) & 0x00ff_00ff
        return alphaGreen | redBlue
    }

    /// How far a residual is from zero, channel by channel (255 counts as -1).
    @inline(__always)
    static func magnitude(_ residual: UInt32) -> Int {
        var sum = 0
        for shift: UInt32 in [24, 16, 8, 0] {
            let value = channel(residual, shift)
            sum += min(value, 256 - value)
        }
        return sum
    }

    // MARK: Entropy coding

    /// A pixel, or a run of them repeating the pixels a fixed distance back.
    enum Token {
        case literal(UInt32)
        /// `distanceCode` is VP8L's: 1 for the pixel above, 2 for the one to the left.
        case copy(length: Int, distanceCode: Int)
    }

    /// The longest run VP8L copies at once.
    static let maxCopy = 4096

    /// Runs that repeat the pixel to the left or the row above, the rest as literals.
    static func tokens(_ argb: [UInt32], width: Int) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(argb.count / 4)
        argb.withUnsafeBufferPointer { p in
            let n = p.count
            func run(_ i: Int, from j: Int) -> Int {
                var length = 0
                while i + length < n, length < maxCopy, p[i + length] == p[j + length] { length += 1 }
                return length
            }
            var i = 0
            while i < n {
                let left = i >= 1 ? run(i, from: i - 1) : 0
                let above = i >= width ? run(i, from: i - width) : 0
                if max(left, above) >= 3 {
                    tokens.append(left >= above ? .copy(length: left, distanceCode: 2) : .copy(length: above, distanceCode: 1))
                    i += max(left, above)
                } else {
                    tokens.append(.literal(p[i]))
                    i += 1
                }
            }
        }
        return tokens
    }

    /// VP8L's prefix coding of a length or distance (1 and up): a symbol and extra bits.
    static func prefix(_ value: Int) -> (symbol: Int, extraBits: Int, extra: UInt32) {
        if value <= 4 { return (value - 1, 0, 0) }
        let v = value - 1
        let highest = Int.bitWidth - 1 - v.leadingZeroBitCount
        let second = (v >> (highest - 1)) & 1
        let extraBits = highest - 1
        return (2 * highest + second, extraBits, UInt32(v & ((1 << extraBits) - 1)))
    }

    /// An image as VP8L codes it: no colour cache, (for the main image) one group of prefix
    /// codes, then each pixel as green, red, blue, alpha, or a copied run.
    static func writeImage(_ argb: [UInt32], width: Int, into writer: inout BitWriter, isMain: Bool) {
        writer.write(0, 1)
        if isMain { writer.write(0, 1) }
        let tokens = tokens(argb, width: width)
        var green = [Int](repeating: 0, count: 256 + 24), red = [Int](repeating: 0, count: 256)
        var blue = [Int](repeating: 0, count: 256), alpha = [Int](repeating: 0, count: 256)
        var distance = [Int](repeating: 0, count: 40)
        for token in tokens {
            switch token {
            case .literal(let p):
                green[Int((p >> 8) & 0xff)] += 1
                red[Int((p >> 16) & 0xff)] += 1
                blue[Int(p & 0xff)] += 1
                alpha[Int(p >> 24)] += 1
            case .copy(let length, let distanceCode):
                green[256 + prefix(length).symbol] += 1
                distance[prefix(distanceCode).symbol] += 1
            }
        }
        let codes = [green, red, blue, alpha, distance].map { writeCode(for: $0, into: &writer) }
        for token in tokens {
            switch token {
            case .literal(let p):
                codes[0].write(Int((p >> 8) & 0xff), into: &writer)
                codes[1].write(Int((p >> 16) & 0xff), into: &writer)
                codes[2].write(Int(p & 0xff), into: &writer)
                codes[3].write(Int(p >> 24), into: &writer)
            case .copy(let length, let distanceCode):
                let lengthPrefix = prefix(length), distancePrefix = prefix(distanceCode)
                codes[0].write(256 + lengthPrefix.symbol, into: &writer)
                writer.write(lengthPrefix.extra, lengthPrefix.extraBits)
                codes[4].write(distancePrefix.symbol, into: &writer)
                writer.write(distancePrefix.extra, distancePrefix.extraBits)
            }
        }
    }

    struct PrefixCode {
        var lengths: [Int]
        var codes: [UInt32]

        init(lengths: [Int]) {
            self.lengths = lengths
            codes = Huffman.canonicalCodes(lengths)
        }

        func write(_ symbol: Int, into writer: inout BitWriter) {
            let length = lengths[symbol]
            if length > 0 { writer.write(codes[symbol], length) }
        }
    }

    /// The order VP8L lists the code-length code's lengths in.
    static let codeLengthOrder = [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]

    /// Writes the prefix code for symbols with these counts, and returns it.
    static func writeCode(for counts: [Int], into writer: inout BitWriter) -> PrefixCode {
        let used = counts.indices.filter { counts[$0] > 0 }
        if used.count <= 2, used.allSatisfy({ $0 < 256 }) {
            // A "simple" code: one symbol takes no bits; two take one each.
            let symbols = used.isEmpty ? [0] : used
            writer.write(1, 1)
            writer.write(UInt32(symbols.count - 1), 1)
            if symbols[0] < 2 {
                writer.write(0, 1)
                writer.write(UInt32(symbols[0]), 1)
            } else {
                writer.write(1, 1)
                writer.write(UInt32(symbols[0]), 8)
            }
            if symbols.count == 2 { writer.write(UInt32(symbols[1]), 8) }
            var lengths = [Int](repeating: 0, count: counts.count)
            if symbols.count == 2 { symbols.forEach { lengths[$0] = 1 } }
            return PrefixCode(lengths: lengths)
        }

        let lengths = Huffman.lengths(for: counts, limit: 15)
        // The lengths themselves, each a symbol 0–15 of the code-length code.
        var lengthCounts = [Int](repeating: 0, count: 19)
        lengths.forEach { lengthCounts[$0] += 1 }
        // A code needs two symbols at least; a stand-in second one is simply never used.
        if lengthCounts.filter({ $0 > 0 }).count < 2 {
            lengthCounts[lengthCounts[0] == 0 ? 0 : 1] += 1
        }
        let lengthCode = PrefixCode(lengths: Huffman.lengths(for: lengthCounts, limit: 7))
        var listed = codeLengthOrder.count
        while listed > 4, lengthCode.lengths[codeLengthOrder[listed - 1]] == 0 { listed -= 1 }
        writer.write(0, 1)
        writer.write(UInt32(listed - 4), 4)
        for i in 0..<listed { writer.write(UInt32(lengthCode.lengths[codeLengthOrder[i]]), 3) }
        writer.write(0, 1) // Every symbol's length follows.
        for length in lengths { lengthCode.write(length, into: &writer) }
        return PrefixCode(lengths: lengths)
    }
}

/// Huffman code lengths and canonical codes, as DEFLATE and VP8L build them.
enum Huffman {
    /// Code lengths for symbols with these counts (0 for unused ones), none over `limit`. Needs
    /// two used symbols at least.
    static func lengths(for counts: [Int], limit: Int) -> [Int] {
        var adjusted = counts
        var floor = 1
        while true {
            let lengths = unlimitedLengths(for: adjusted)
            if (lengths.max() ?? 0) <= limit { return lengths }
            // Too deep: evening out the rarest counts flattens the tree.
            floor *= 2
            adjusted = counts.map { $0 == 0 ? 0 : max($0, floor) }
        }
    }

    private static func unlimitedLengths(for counts: [Int]) -> [Int] {
        struct Node { var weight: Int; var symbols: [Int] }
        var nodes = counts.indices.filter { counts[$0] > 0 }.map { Node(weight: counts[$0], symbols: [$0]) }
        var lengths = [Int](repeating: 0, count: counts.count)
        if nodes.count == 1 { lengths[nodes[0].symbols[0]] = 1 }
        while nodes.count > 1 {
            nodes.sort { $0.weight > $1.weight }
            let a = nodes.removeLast(), b = nodes.removeLast()
            for symbol in a.symbols + b.symbols { lengths[symbol] += 1 }
            nodes.append(Node(weight: a.weight + b.weight, symbols: a.symbols + b.symbols))
        }
        return lengths
    }

    /// Canonical codes for these lengths, bit-reversed for a writer that fills bytes from the
    /// low bit.
    static func canonicalCodes(_ lengths: [Int]) -> [UInt32] {
        let maxLength = lengths.max() ?? 0
        guard maxLength > 0 else { return [UInt32](repeating: 0, count: lengths.count) }
        var countOfLength = [Int](repeating: 0, count: maxLength + 1)
        lengths.filter { $0 > 0 }.forEach { countOfLength[$0] += 1 }
        var next = [UInt32](repeating: 0, count: maxLength + 1)
        var code: UInt32 = 0
        for length in 1...maxLength {
            code = (code + UInt32(countOfLength[length - 1])) << 1
            next[length] = code
        }
        return lengths.map { length in
            guard length > 0 else { return 0 }
            let value = next[length]
            next[length] += 1
            var reversed: UInt32 = 0
            for bit in 0..<length where value & (1 << (length - 1 - bit)) != 0 { reversed |= 1 << bit }
            return reversed
        }
    }
}

/// Writes bits into bytes from the low bit up, as VP8L (and DEFLATE) read them.
struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var buffer: UInt64 = 0
    private var count = 0

    mutating func write(_ value: UInt32, _ bits: Int) {
        guard bits > 0 else { return }
        buffer |= UInt64(value & UInt32(truncatingIfNeeded: (UInt64(1) << bits) - 1)) << count
        count += bits
        while count >= 8 {
            bytes.append(UInt8(truncatingIfNeeded: buffer))
            buffer >>= 8
            count -= 8
        }
    }

    mutating func flush() {
        if count > 0 { bytes.append(UInt8(truncatingIfNeeded: buffer)) }
        buffer = 0
        count = 0
    }
}

private extension Data {
    mutating func append(littleEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
