import ImageIO
import XCTest
@testable import Tuff

/// "Download Image › format": Tuff's own lossless WebP encoder must give back exactly the
/// pixels it was handed (macOS's decoder reads it), and the other formats come out as asked.
final class ImageConversionTests: XCTestCase {
    /// An image with smooth gradients, noise, hard edges and (optionally) partial transparency,
    /// so every predictor and odd block sizes get used.
    private func testImage(width: Int, height: Int, alpha: Bool) -> CGImage {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let noise = UInt8.random(in: 0...20, using: &generator)
                bytes[i] = UInt8((x * 255) / max(1, width - 1))
                bytes[i + 1] = (x / 7 + y / 5) % 2 == 0 ? 200 : 30 &+ noise
                bytes[i + 2] = UInt8((y * 255) / max(1, height - 1)) &+ noise
                // Fully opaque or fully clear, so premultiplying loses nothing to compare against.
                bytes[i + 3] = alpha && (x + y) % 9 == 0 ? 0 : 255
                if bytes[i + 3] == 0 { bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0 }
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func decode(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testWebPRoundTripsExactly() throws {
        for (width, height, alpha) in [(1, 1, false), (2, 3, true), (37, 19, false), (64, 64, true), (301, 157, true)] {
            let image = testImage(width: width, height: height, alpha: alpha)
            let data = try XCTUnwrap(WebPLosslessEncoder.encode(image))
            XCTAssertEqual(String(decoding: data.prefix(4), as: UTF8.self), "RIFF")
            XCTAssertEqual(String(decoding: data[8..<16], as: UTF8.self), "WEBPVP8L")
            let decoded = try decode(data)
            XCTAssertEqual(decoded.width, width)
            XCTAssertEqual(decoded.height, height)
            XCTAssertEqual(
                WebPLosslessEncoder.pixels(of: decoded), WebPLosslessEncoder.pixels(of: image),
                "\(width)×\(height) alpha=\(alpha)"
            )
        }
    }

    func testHuffmanLengthsStayWithinTheLimit() {
        // Fibonacci-like counts make the deepest unlimited tree.
        var counts = [1, 1]
        while counts.count < 40 { counts.append(counts[counts.count - 1] + counts[counts.count - 2]) }
        let lengths = Huffman.lengths(for: counts, limit: 15)
        XCTAssertLessThanOrEqual(lengths.max() ?? 0, 15)
        // A complete code: Kraft's sum is exactly 1.
        XCTAssertEqual(lengths.reduce(0.0) { $0 + pow(2, -Double($1)) }, 1, accuracy: 1e-12)
    }

    func testOtherFormats() throws {
        let image = testImage(width: 40, height: 30, alpha: true)
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let source = CGImageSourceCreateWithData(png, nil)
        for format in ImageFormat.allCases {
            let data = try XCTUnwrap(ImageConversion.encode(source, data: png as Data, as: format), format.title)
            let type = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String?)
            XCTAssertEqual(ImageFormat(typeIdentifier: type), format)
            XCTAssertEqual(try decode(data).width, 40)
        }
    }

    func testConvertingAFileReplacesIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("picture.png")
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, testImage(width: 8, height: 8, alpha: false), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try (png as Data).write(to: file)

        // Already that format: nothing to do.
        XCTAssertNil(ImageConversion.encodedFile(file, as: .png))
        let jpeg = try XCTUnwrap(ImageConversion.encodedFile(file, as: .jpeg))
        let converted = try XCTUnwrap(ImageConversion.replace(file, with: jpeg, as: .jpeg))
        XCTAssertEqual(converted.lastPathComponent, "picture.jpg")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

extension ImageConversionTests {
    /// Flat areas come out as copied runs, not a bit per channel per pixel.
    func testFlatImagesStaySmall() throws {
        let width = 400, height = 300
        let bytes: [UInt8] = (0..<width * height * 4).map { i in i % 4 == 3 ? 255 : (i % 4 == 0 ? 240 : 120) }
        let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        let data = try XCTUnwrap(WebPLosslessEncoder.encode(image))
        XCTAssertLessThan(data.count, 1000)
        XCTAssertEqual(WebPLosslessEncoder.pixels(of: try decode(data)), WebPLosslessEncoder.pixels(of: image))
    }

    func testPrefixCodingMatchesTheDecoder() {
        for value in 1...WebPLosslessEncoder.maxCopy {
            let (symbol, extraBits, extra) = WebPLosslessEncoder.prefix(value)
            // VP8L's decoding of a prefix symbol and its extra bits.
            let decoded: Int
            if symbol < 4 {
                decoded = symbol + 1
            } else {
                let bits = (symbol - 2) >> 1
                XCTAssertEqual(bits, extraBits)
                decoded = ((2 + (symbol & 1)) << bits) + Int(extra) + 1
            }
            XCTAssertEqual(decoded, value)
        }
    }
}

extension ImageConversionTests {
    /// A tiny image whose every pixel is different, stored with an EXIF orientation.
    private func orientedFile(_ orientation: Int, type: String = "public.tiff", image: CGImage) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Where each upright pixel comes from in the stored one, by EXIF's definitions.
    private func storedPixel(forUpright x: Int, _ y: Int, orientation: Int, width w: Int, height h: Int) -> (Int, Int) {
        switch orientation {
        case 2: (w - 1 - x, y)
        case 3: (w - 1 - x, h - 1 - y)
        case 4: (x, h - 1 - y)
        case 5: (y, x)
        case 6: (y, h - 1 - x)
        case 7: (w - 1 - y, h - 1 - x)
        case 8: (w - 1 - y, x)
        default: (x, y)
        }
    }

    /// Photos stored sideways or mirrored (all eight EXIF orientations) come out upright, at
    /// full size, in every format, with no orientation left in the file to turn them again.
    func testEveryOrientationComesOutUpright() throws {
        let w = 5, h = 3
        var bytes = [UInt8]()
        for i in 0..<(w * h) { bytes += [UInt8(i * 16), UInt8(255 - i * 16), UInt8((i * 97) % 256), 255] }
        let stored = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        let storedPixels = try XCTUnwrap(WebPLosslessEncoder.pixels(of: stored))
        for orientation in 1...8 {
            let file = try orientedFile(orientation, image: stored)
            let source = CGImageSourceCreateWithData(file as CFData, nil)
            let (uw, uh) = orientation >= 5 ? (h, w) : (w, h)
            var expected = [UInt32]()
            for y in 0..<uh {
                for x in 0..<uw {
                    let (sx, sy) = storedPixel(forUpright: x, y, orientation: orientation, width: w, height: h)
                    expected.append(storedPixels[sy * w + sx])
                }
            }
            // ImageIO's own idea of upright agrees with the table above.
            let upright = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(try XCTUnwrap(source), 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(w, h),
            ] as CFDictionary))
            XCTAssertEqual(WebPLosslessEncoder.pixels(of: upright), expected, "ImageIO, orientation \(orientation)")

            for format in ImageFormat.allCases {
                let data = try XCTUnwrap(ImageConversion.encode(source, data: file, as: format), "\(format.title) \(orientation)")
                let out = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                let properties = CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as? [CFString: Any]
                XCTAssertEqual((properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1, 1, "\(format.title) \(orientation)")
                let decoded = try decode(data)
                XCTAssertEqual([decoded.width, decoded.height], [uw, uh], "\(format.title) \(orientation)")
                guard format == .png || format == .webp else { continue }
                XCTAssertEqual(WebPLosslessEncoder.pixels(of: decoded), expected, "\(format.title) \(orientation)")
            }
        }
    }

    /// Turning a wide-colour, 16-bit picture keeps its colour space and depth.
    func testOrientingKeepsWideColour() throws {
        let w = 4, h = 2
        let words: [UInt16] = (0..<(w * h * 4)).map { UInt16(truncatingIfNeeded: $0 * 4000) | ($0 % 4 == 3 ? 0xffff : 0) }
        let stored = CGImage(
            width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
            provider: CGDataProvider(data: words.withUnsafeBytes { Data($0) } as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        let file = try orientedFile(6, type: "public.png", image: stored)
        let source = CGImageSourceCreateWithData(file as CFData, nil)
        let data = try XCTUnwrap(ImageConversion.encode(source, data: file, as: .png))
        let decoded = try decode(data)
        XCTAssertEqual([decoded.width, decoded.height], [h, w])
        XCTAssertEqual(decoded.bitsPerComponent, 16)
        XCTAssertEqual(decoded.colorSpace?.name, CGColorSpace.displayP3)
    }
}
