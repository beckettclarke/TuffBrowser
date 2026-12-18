import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// An image file opened in the viewer: what ImageIO says about it, and the pictures made from it
/// (the one on show, a small copy for the backdrop, colours and favicon, and animation frames).
///
/// Everything here is plain ImageIO / Core Graphics with no UI, so it can run off the main thread
/// and be tested on its own.
final class ImageDocument: @unchecked Sendable {
    let file: URL
    let source: CGImageSource
    let info: ImageInfo
    /// The frame a still image shows (the largest icon in an .ico, the primary image of a HEIC).
    let stillIndex: Int
    /// Seconds each frame stays up, for an animation; empty for a still image.
    let frameDelays: [Double]

    /// The most pixels the viewer decodes for display. A bigger image is shown scaled down to
    /// this (its true size still shows in the inspector): a 100 MP photo would otherwise take
    /// 400 MB of memory, and past 16,384 pixels a side the GPU can't hold it as one texture.
    static let maxDisplayPixels = 48_000_000
    static let maxDisplaySide = 16_384

    init?(file: URL) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, options), CGImageSourceGetCount(source) > 0 else { return nil }
        self.file = file
        self.source = source
        let count = CGImageSourceGetCount(source)
        let type = CGImageSourceGetType(source) as String?

        var still = CGImageSourceGetPrimaryImageIndex(source)
        if type.flatMap(UTType.init)?.conforms(to: .ico) == true || type == "com.microsoft.ico" {
            // An icon file holds several sizes; show the biggest.
            still = (0..<count).max { Self.pixelArea(source, $0) < Self.pixelArea(source, $1) } ?? 0
        }
        if still >= count { still = 0 }
        stillIndex = still

        let delays = count > 1 ? (0..<count).map { Self.frameDelay(source, $0) } : []
        // Several frames with timings make an animation; several without (a HEIC's depth map,
        // an icon's sizes) don't.
        frameDelays = delays.allSatisfy({ $0 != nil }) ? delays.map { Self.displayDelay($0!) } : []

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, still, nil) as? [CFString: Any] else { return nil }
        let fileSize = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init)
        info = ImageInfo(properties: properties, typeIdentifier: type, fileSize: fileSize,
                         frameCount: frameDelays.isEmpty ? 1 : count, duration: frameDelays.isEmpty ? nil : frameDelays.reduce(0, +))
        guard info.pixelWidth > 0, info.pixelHeight > 0 else { return nil }
    }

    var isAnimated: Bool { frameDelays.count > 1 }

    // MARK: Decoding

    /// The still image (or an animation's first frame) the right way up, decoded and scaled down
    /// to the display limits if it is bigger. Slow for a big image: run it off the main thread.
    func displayImage() -> CGImage? {
        let width = info.pixelWidth, height = info.pixelHeight
        let scale = Self.displayScale(width: width, height: height)
        let side = Int((CGFloat(max(width, height)) * scale).rounded())
        // The thumbnail call is the one that applies the EXIF orientation; asked for the full
        // size, it decodes the whole image rather than an embedded preview.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let index = isAnimated ? 0 : stillIndex
        if let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) { return image }
        return CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// How much a `width` × `height` image is scaled down to be shown (1 when it fits).
    static func displayScale(width: Int, height: Int) -> CGFloat {
        let pixels = CGFloat(width) * CGFloat(height)
        var scale: CGFloat = 1
        if pixels > CGFloat(maxDisplayPixels) { scale = sqrt(CGFloat(maxDisplayPixels) / pixels) }
        let side = CGFloat(max(width, height))
        if side * scale > CGFloat(maxDisplaySide) { scale = CGFloat(maxDisplaySide) / side }
        return scale
    }

    /// A small copy, the right way up, no more than `side` pixels across.
    func thumbnail(side: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, isAnimated ? 0 : stillIndex, options as CFDictionary)
    }

    /// One frame of an animation. ImageIO keeps the decoder's state, so asking for them in order
    /// is cheap.
    func frame(_ index: Int) -> CGImage? {
        CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// The bytes of the file, for copying and converting.
    func data() -> Data? { try? Data(contentsOf: file, options: .mappedIfSafe) }

    /// The image to save or copy for frame `index` (the still image, for a still): its true size,
    /// however big, the right way up. Slow for a big image: run it off the main thread.
    static func fullImage(_ source: CGImageSource, index: Int, animated: Bool) -> CGImage? {
        if animated {
            return CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        // As in `displayImage`: the thumbnail call applies the EXIF orientation.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if width > 0, height > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) { return image }
        return CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// A PNG of frame `index` of the image file in `data` at its true size, turned and flipped as
    /// the viewer shows it. Slow for a big image (2.4 s for 48 MP): never on the main thread
    /// unless another app is waiting for it.
    static func png(from data: Data, index: Int, animated: Bool, orientation: ImageOrientation) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = fullImage(source, index: index, animated: animated),
              let turned = orientation.apply(to: image) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, turned, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    /// Frame `index` turned and flipped as the viewer shows it, for printing: at its true size,
    /// or scaled down to `maxPixels`. Slow for a big image: off the main thread.
    static func printImage(from data: Data, index: Int, animated: Bool, orientation: ImageOrientation, maxPixels: CGSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = fullImage(source, index: index, animated: animated),
              let turned = orientation.apply(to: image) else { return nil }
        let width = Int(maxPixels.width), height = Int(maxPixels.height)
        guard width > 0, height > 0, width < turned.width || height < turned.height else { return turned }
        let space = turned.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return turned }
        context.interpolationQuality = .high
        context.draw(turned, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? turned
    }

    // MARK: Helpers

    private static func pixelArea(_ source: CGImageSource, _ index: Int) -> Double {
        let p = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        return Double(p?[kCGImagePropertyPixelWidth] as? Int ?? 0) * Double(p?[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    private static func frameDelay(_ source: CGImageSource, _ index: Int) -> Double? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let pairs: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyHEICSDictionary, kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
        ]
        for (dictionary, unclamped, clamped) in pairs {
            guard let d = properties?[dictionary] as? [CFString: Any] else { continue }
            if let value = (d[unclamped] as? Double) ?? (d[clamped] as? Double) { return value }
        }
        return nil
    }

    /// Browsers show frames timed under 20 ms at 100 ms (old GIFs counted on it), and so does this.
    static func displayDelay(_ delay: Double) -> Double {
        delay.isFinite && delay >= 0.02 ? delay : 0.1
    }
}

// MARK: - What the file says about itself

struct ImageInfo {
    /// The size it shows at, the right way up.
    var pixelWidth: Int
    var pixelHeight: Int
    var typeIdentifier: String?
    var fileSize: Int64?
    var colorModel: String?
    var profileName: String?
    var bitDepth: Int?
    var hasAlpha: Bool
    var dpi: Double?
    var frameCount: Int
    /// An animation's length in seconds.
    var duration: Double?

    var cameraMake: String?
    var cameraModel: String?
    var lens: String?
    var exposureTime: Double?
    var fNumber: Double?
    var iso: Int?
    var focalLength: Double?
    var focalLength35: Int?
    var dateTaken: Date?
    var software: String?
    var latitude: Double?
    var longitude: Double?
    var altitude: Double?

    init(properties p: [CFString: Any], typeIdentifier: String?, fileSize: Int64?, frameCount: Int, duration: Double?) {
        let width = p[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = p[kCGImagePropertyOrientation] as? Int ?? 1
        // Orientations 5–8 turn the picture a quarter: it shows taller than it is stored.
        let turned = (5...8).contains(orientation)
        pixelWidth = turned ? height : width
        pixelHeight = turned ? width : height
        self.typeIdentifier = typeIdentifier
        self.fileSize = fileSize
        self.frameCount = frameCount
        self.duration = duration
        colorModel = p[kCGImagePropertyColorModel] as? String
        profileName = (p[kCGImagePropertyProfileName] as? String)?.trimmed.nilIfEmpty
        bitDepth = p[kCGImagePropertyDepth] as? Int
        hasAlpha = p[kCGImagePropertyHasAlpha] as? Bool ?? false
        dpi = (p[kCGImagePropertyDPIWidth] as? Double).flatMap {
            $0 > 0 && Int(exactly: $0.rounded()) != nil ? $0 : nil
        }

        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        cameraMake = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmed.nilIfEmpty
        cameraModel = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmed.nilIfEmpty
        software = (tiff[kCGImagePropertyTIFFSoftware] as? String)?.trimmed.nilIfEmpty
        lens = (exif[kCGImagePropertyExifLensModel] as? String)?.trimmed.nilIfEmpty
        exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double
        fNumber = exif[kCGImagePropertyExifFNumber] as? Double
        iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        focalLength = exif[kCGImagePropertyExifFocalLength] as? Double
        focalLength35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int
        let taken = (exif[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff[kCGImagePropertyTIFFDateTime] as? String)
        dateTaken = taken.flatMap { Self.exifDate($0, offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String) }

        if let lat = gps[kCGImagePropertyGPSLatitude] as? Double, let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
            latitude = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S" ? -lat : lat
            longitude = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W" ? -lon : lon
            if let alt = gps[kCGImagePropertyGPSAltitude] as? Double {
                altitude = (gps[kCGImagePropertyGPSAltitudeRef] as? Int) == 1 ? -alt : alt
            }
        }
    }

    /// "2026:12:03 14:22:10", in the photo's own time zone when it says, else this Mac's.
    static func exifDate(_ text: String, offset: String?) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        if let offset, let zone = Self.timeZone(offset) { formatter.timeZone = zone }
        return formatter.date(from: text.trimmed)
    }

    private static func timeZone(_ offset: String) -> TimeZone? {
        let parts = offset.trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first, let hours = Int(first), (-18...18).contains(hours),
              let minutes = parts.count == 2 ? Int(parts[1]) : 0, (0...59).contains(minutes) else { return nil }
        let sign = first.hasPrefix("-") ? -1 : 1
        return TimeZone(secondsFromGMT: hours * 3600 + sign * minutes * 60)
    }

    // MARK: As the viewer shows it

    /// "JPEG", "PNG", "HEIC"…
    var formatName: String {
        guard let id = typeIdentifier, let type = UTType(id) else { return "Image" }
        if let ext = type.preferredFilenameExtension {
            let named = ["jpeg": "JPEG", "jpg": "JPEG", "tiff": "TIFF", "tif": "TIFF", "ico": "ICO", "heic": "HEIC", "heif": "HEIF"]
            return named[ext] ?? ext.uppercased()
        }
        return type.localizedDescription ?? "Image"
    }

    var dimensions: String { "\(pixelWidth) × \(pixelHeight)" }

    var fileSizeText: String? { fileSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } }

    var megapixels: String {
        let mp = Double(pixelWidth) * Double(pixelHeight) / 1_000_000
        return mp >= 10 ? String(format: "%.0f MP", mp) : String(format: "%.1f MP", mp)
    }

    /// "16:9", or "2.35:1" when the sides don't make a small ratio.
    var aspectRatio: String {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let d = max(1, gcd(pixelWidth, pixelHeight))
        let w = pixelWidth / d, h = pixelHeight / d
        if w <= 32, h <= 32 { return "\(w):\(h)" }
        let ratio = Double(max(pixelWidth, pixelHeight)) / Double(max(1, min(pixelWidth, pixelHeight)))
        let text = String(format: "%.2f:1", ratio)
        return pixelWidth >= pixelHeight ? text : "1:" + String(format: "%.2f", ratio)
    }

    var camera: String? {
        guard let model = cameraModel else { return cameraMake }
        // "Apple" + "iPhone 15 Pro"; "Canon" + "Canon EOS R5" already says it.
        if let make = cameraMake, !model.lowercased().hasPrefix(make.lowercased().split(separator: " ").first.map(String.init) ?? make.lowercased()) {
            return "\(make) \(model)"
        }
        return model
    }

    /// "1/250 s · ƒ/1.8 · ISO 100"
    var exposure: String? {
        var parts: [String] = []
        if let t = exposureTime, t.isFinite, t > 0 {
            if t >= 1 {
                parts.append(String(format: "%g s", (t * 10).rounded() / 10))
            } else if let denominator = Int(exactly: (1 / t).rounded()) {
                parts.append("1/\(denominator) s")
            }
        }
        if let f = fNumber, f > 0 { parts.append(String(format: "ƒ/%g", (f * 10).rounded() / 10)) }
        if let iso, iso > 0 { parts.append("ISO \(iso)") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "6.8 mm (24 mm equivalent)"
    var focal: String? {
        guard let f = focalLength, f > 0 else { return nil }
        let base = String(format: "%g mm", (f * 10).rounded() / 10)
        if let e = focalLength35, e > 0, abs(Double(e) - f) > 0.5 { return base + " (\(e) mm equivalent)" }
        return base
    }

    var hasCameraDetails: Bool { camera != nil || lens != nil || exposure != nil || focal != nil || dateTaken != nil }

    var hasLocation: Bool { latitude != nil && longitude != nil }

    /// "43.65320° N, 79.38320° W"
    var coordinates: String? {
        guard let lat = latitude, let lon = longitude else { return nil }
        return String(format: "%.5f° %@, %.5f° %@", abs(lat), lat >= 0 ? "N" : "S", abs(lon), lon >= 0 ? "E" : "W")
    }

    /// "RGB · Display P3"
    var colorDescription: String? {
        let parts = [colorModel.map { $0 == "Gray" ? "Greyscale" : $0 }, profileName].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Colours

/// A colour that makes up part of an image, and how much of it.
struct KeyColor: Equatable {
    var red: Double
    var green: Double
    var blue: Double
    /// Of the image's visible pixels, 0–1.
    var share: Double

    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    var hex: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }
    var luminance: Double { ImageAnalysisMath.luminance(red, green, blue) }
}

/// What the backdrop and the inspector need from an image's pixels, worked out from a small copy.
struct ImageAppearance {
    /// The main colours, most common first.
    var keyColors: [KeyColor]
    /// How light the whole image is (0 black – 1 white), transparent parts left out.
    var averageLuminance: Double
    /// How light what touches the image's edge is: what the backdrop must stand apart from.
    var edgeLuminance: Double
    /// How light the blurred backdrop made from it is, before toning (a see-through picture is
    /// blurred over grey, so this can differ from `averageLuminance`).
    var backdropLuminance: Double?

    static let neutral = ImageAppearance(keyColors: [], averageLuminance: 0.5, edgeLuminance: 0.5)
}

enum ImageAnalysisMath {
    /// Rec. 709 weights on the sRGB values as they are: close enough to how light a colour looks.
    static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    /// The pixels of `image` drawn into `side` × `side` (or less, keeping its shape) sRGB RGBA,
    /// not premultiplied.
    static func pixels(of image: CGImage, side: Int) -> (rgba: [UInt8], width: Int, height: Int)? {
        let scale = min(1, CGFloat(side) / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        // Un-premultiply, so a half-clear red still counts as red.
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let a = Int(bytes[i + 3])
            guard a > 0, a < 255 else { continue }
            for c in 0..<3 { bytes[i + c] = UInt8(min(255, Int(bytes[i + c]) * 255 / a)) }
        }
        return (bytes, width, height)
    }

    /// How light `image` is on average, see-through parts left out.
    static func averageLuminance(of image: CGImage) -> Double? {
        guard let (rgba, width, height) = pixels(of: image, side: 24) else { return nil }
        var total = 0.0, weight = 0.0
        for i in stride(from: 0, to: width * height * 4, by: 4) {
            let a = Double(rgba[i + 3]) / 255
            total += luminance(Double(rgba[i]) / 255, Double(rgba[i + 1]) / 255, Double(rgba[i + 2]) / 255) * a
            weight += a
        }
        return weight > 0 ? total / weight : nil
    }

    static func appearance(of image: CGImage) -> ImageAppearance {
        guard let (rgba, width, height) = pixels(of: image, side: 64) else { return .neutral }
        var samples: [(r: Double, g: Double, b: Double, a: Double)] = []
        samples.reserveCapacity(width * height)
        var total = 0.0, weight = 0.0
        var edge = 0.0, edgeWeight = 0.0, edgeCount = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let a = Double(rgba[i + 3]) / 255
                let r = Double(rgba[i]) / 255, g = Double(rgba[i + 1]) / 255, b = Double(rgba[i + 2]) / 255
                let l = luminance(r, g, b)
                if a > 0.05 { samples.append((r, g, b, a)) }
                total += l * a
                weight += a
                if x == 0 || y == 0 || x == width - 1 || y == height - 1 {
                    edge += l * a
                    edgeWeight += a
                    edgeCount += 1
                }
            }
        }
        let average = weight > 0 ? total / weight : 0.5
        // A picture whose edge is mostly see-through (a logo, an icon) stands out by what it
        // draws, not by its empty border.
        let edgeLuminance = edgeCount > 0 && edgeWeight / edgeCount > 0.5 ? edge / edgeWeight : average
        return ImageAppearance(keyColors: keyColors(samples, count: 5), averageLuminance: average, edgeLuminance: edgeLuminance)
    }

    /// The main colours by k-means, started from colours far apart so the result doesn't change
    /// from one run to the next. Colours too close to a bigger one are merged into it.
    static func keyColors(_ samples: [(r: Double, g: Double, b: Double, a: Double)], count: Int) -> [KeyColor] {
        guard !samples.isEmpty else { return [] }
        func distance(_ a: (Double, Double, Double), _ b: (Double, Double, Double)) -> Double {
            let dr = a.0 - b.0, dg = a.1 - b.1, db = a.2 - b.2
            return dr * dr * 0.3 + dg * dg * 0.59 + db * db * 0.11
        }
        let points = samples.map { ($0.r, $0.g, $0.b) }
        var centers: [(Double, Double, Double)] = []
        // First the mean, then each time the sample farthest from every centre so far.
        let mean = points.reduce((0.0, 0.0, 0.0)) { ($0.0 + $1.0, $0.1 + $1.1, $0.2 + $1.2) }
        centers.append((mean.0 / Double(points.count), mean.1 / Double(points.count), mean.2 / Double(points.count)))
        while centers.count < count {
            var best = -1.0, pick = points[0]
            for p in points {
                let d = centers.map { distance(p, $0) }.min() ?? 0
                if d > best { best = d; pick = p }
            }
            if best < 0.0005 { break }
            centers.append(pick)
        }
        var assignment = [Int](repeating: 0, count: points.count)
        for _ in 0..<10 {
            for (i, p) in points.enumerated() {
                var nearest = 0, nearestDistance = Double.infinity
                for (c, center) in centers.enumerated() {
                    let d = distance(p, center)
                    if d < nearestDistance { nearestDistance = d; nearest = c }
                }
                assignment[i] = nearest
            }
            var sums = [(Double, Double, Double, Double)](repeating: (0, 0, 0, 0), count: centers.count)
            for (i, p) in points.enumerated() {
                let c = assignment[i]
                sums[c] = (sums[c].0 + p.0, sums[c].1 + p.1, sums[c].2 + p.2, sums[c].3 + 1)
            }
            for c in centers.indices where sums[c].3 > 0 {
                centers[c] = (sums[c].0 / sums[c].3, sums[c].1 / sums[c].3, sums[c].2 / sums[c].3)
            }
        }
        var counts = [Int](repeating: 0, count: centers.count)
        for c in assignment { counts[c] += 1 }
        var colors = centers.indices
            .filter { counts[$0] > 0 }
            .map { KeyColor(red: centers[$0].0, green: centers[$0].1, blue: centers[$0].2, share: Double(counts[$0]) / Double(points.count)) }
            .sorted { $0.share > $1.share }
        // Merge near-duplicates into the more common one.
        var merged: [KeyColor] = []
        for color in colors {
            if let i = merged.firstIndex(where: { distance(($0.red, $0.green, $0.blue), (color.red, color.green, color.blue)) < 0.004 }) {
                merged[i].share += color.share
            } else {
                merged.append(color)
            }
        }
        colors = merged.filter { $0.share >= 0.01 }
        return colors
    }
}

// MARK: - Backdrop

/// The backdrop behind the image: the image itself, blurred out of recognition, then darkened
/// (light: washed out) towards a lightness picked to stand apart from the image's edge, so the
/// image's bounds always show: a black picture gets a lifted backdrop in dark mode, a white one a
/// greyed backdrop in light mode.
struct BackdropTone: Equatable {
    /// True: the backdrop is washed towards white; false: darkened towards black.
    var towardsWhite: Bool
    /// How strongly, 0–1.
    var amount: Double
    /// The lightness it ends up at, roughly.
    var target: Double

    static func make(averageLuminance: Double, edgeLuminance edge: Double, dark: Bool) -> BackdropTone {
        let target: Double
        if dark {
            // Normally a deep shade; lifted when the image's edge is itself dark.
            target = edge < 0.24 ? max(0.30, edge + 0.18) : min(0.14, max(0.06, edge - 0.18))
        } else {
            // Normally a pale wash; greyed when the image's edge is itself light.
            target = edge > 0.74 ? min(0.66, edge - 0.18) : max(0.86, min(0.94, edge + 0.18))
        }
        let base = min(max(averageLuminance, 0.001), 0.999)
        if target < base {
            return BackdropTone(towardsWhite: false, amount: min(0.96, 1 - target / base), target: target)
        }
        return BackdropTone(towardsWhite: true, amount: min(0.96, (target - base) / (1 - base)), target: target)
    }
}

enum ImageBackdrop {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The image blurred beyond recognition, a little more saturated, as a small picture to be
    /// stretched over the viewer. Made once per image from its thumbnail.
    static func blurred(_ thumbnail: CGImage) -> CGImage? {
        // Flatten onto mid grey first: a transparent picture would otherwise blur into nothing.
        guard let flat = flattened(thumbnail, side: 96) else { return nil }
        let input = CIImage(cgImage: flat)
        let extent = input.extent
        let blurred = input.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(max(extent.width, extent.height)) * 0.09)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.25])
            .cropped(to: extent)
        return context.createCGImage(blurred, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    private static func flattened(_ image: CGImage, side: Int) -> CGImage? {
        let scale = min(1, CGFloat(side) / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(rect)
        context.interpolationQuality = .medium
        context.draw(image, in: rect)
        return context.makeImage()
    }
}

// MARK: - Orientation

/// How the viewer has turned the picture, on screen only (the file is never changed).
struct ImageOrientation: Equatable {
    /// Quarter turns clockwise, 0–3.
    var quarterTurns = 0
    var flippedHorizontally = false
    var flippedVertically = false

    var isIdentity: Bool { quarterTurns == 0 && !flippedHorizontally && !flippedVertically }

    /// Turns what is on screen. Under a single flip the picture is mirrored, so its own turn goes
    /// the other way.
    mutating func rotate(clockwise: Bool) {
        let mirrored = flippedHorizontally != flippedVertically
        quarterTurns = (quarterTurns + (clockwise != mirrored ? 1 : 3)) % 4
    }

    /// Flips go along the screen's axes, whatever the rotation.
    mutating func flip(horizontal: Bool) {
        if horizontal { flippedHorizontally.toggle() } else { flippedVertically.toggle() }
    }

    /// `image` drawn turned and flipped. Run it off the main thread for a big image.
    func apply(to image: CGImage) -> CGImage? {
        guard !isIdentity else { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let turned = quarterTurns % 2 == 1
        let outW = turned ? h : w, outH = turned ? w : h
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: Int(outW), height: Int(outH), bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .none
        // Core Graphics' y goes up: a clockwise turn on screen is a negative angle here.
        context.translateBy(x: outW / 2, y: outH / 2)
        if flippedHorizontally { context.scaleBy(x: -1, y: 1) }
        if flippedVertically { context.scaleBy(x: 1, y: -1) }
        context.rotate(by: -CGFloat(quarterTurns) * .pi / 2)
        context.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        return context.makeImage()
    }
}

// MARK: - Picking a colour

struct PixelSample: Equatable {
    /// In the image's own pixels (its true size, even when it is shown scaled down).
    var x: Int
    var y: Int
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double

    var hex: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }
    var rgb: String { "rgb(\(Int((red * 255).rounded())), \(Int((green * 255).rounded())), \(Int((blue * 255).rounded())))" }
    var color: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }

    /// The colour of pixel (`x`, `y`) of `image` (top-left origin), in sRGB.
    static func read(_ image: CGImage, x: Int, y: Int) -> (r: Double, g: Double, b: Double, a: Double)? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        let a = Double(bytes[3]) / 255
        guard a > 0 else { return (0, 0, 0, 0) }
        return (min(1, Double(bytes[0]) / 255 / a), min(1, Double(bytes[1]) / 255 / a), min(1, Double(bytes[2]) / 255 / a), a)
    }
}

// MARK: - Search by image

enum ReverseImageSearch {
    /// Google Lens, looking up the image at `url`. Only for images on the web: Lens fetches it.
    static func googleLens(for url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var parts = URLComponents(string: "https://lens.google.com/uploadbyurl")
        parts?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        // `+` would read as a space.
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        return parts?.url
    }
}
