import AppKit
import SwiftUI

/// Draws a web app's Dock icon: the site's icon on the rounded tile every Mac app icon sits on
/// (824 points of a 1024 canvas, with the system's continuous corners and a soft shadow), and
/// writes it as an `.icns` file.
enum WebAppIcon {
    static let canvas = 1024
    static let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    static let cornerRadius: CGFloat = 185

    /// The largest bitmap in `image` (an `.ico` holds several).
    static func bitmap(_ image: NSImage) -> CGImage? {
        let best = image.representations.max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        if let best, best.pixelsWide > 0 {
            var rect = CGRect(x: 0, y: 0, width: best.pixelsWide, height: best.pixelsHigh)
            if let cg = best.cgImage(forProposedRect: &rect, context: nil, hints: nil) { return cg }
        }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// `fullBleed` icons (maskable, Apple touch icons, and any opaque square) fill the tile;
    /// others (a logo on a clear background) sit in its middle on `background`, or on white.
    static func render(_ source: CGImage, fullBleed: Bool, background: NSColor? = nil) -> CGImage? {
        guard let context = makeContext(canvas) else { return nil }
        let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: tile).cgPath
        let fills = fullBleed || isOpaqueSquare(source)
        let logoIsLight = !fills && averageLuminance(source) > 0.86
        let fill: NSColor = if logoIsLight {
            background.flatMap { $0.luminance < 0.7 ? $0 : nil } ?? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        } else {
            .white
        }

        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: NSColor.black.withAlphaComponent(0.3).cgColor)
        context.addPath(path)
        context.setFillColor(fill.cgColor)
        context.fillPath()
        context.restoreGState()

        context.saveGState()
        context.addPath(path)
        context.clip()
        context.interpolationQuality = .high
        let width = CGFloat(source.width), height = CGFloat(source.height)
        if fills {
            // Fill the tile, cropping the longer side.
            let scale = max(tile.width / width, tile.height / height)
            let size = CGSize(width: width * scale, height: height * scale)
            context.draw(source, in: CGRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2,
                                            width: size.width, height: size.height))
        } else {
            // A small favicon blown up to the whole tile is a blur; keep it smaller.
            let share: CGFloat = max(width, height) < 128 ? 0.46 : 0.62
            let scale = tile.width * share / max(width, height)
            let size = CGSize(width: width * scale, height: height * scale)
            context.draw(source, in: CGRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2,
                                            width: size.width, height: size.height))
        }
        context.restoreGState()

        // A hairline edge, as the system draws on light icons.
        context.addPath(path)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.08).cgColor)
        context.setLineWidth(2)
        context.strokePath()
        return context.makeImage()
    }

    /// A plain tile with the site's first letter, when it offers no icon that loads.
    static func letterTile(_ name: String, color: NSColor?) -> CGImage? {
        guard let context = makeContext(canvas) else { return nil }
        let base = color ?? NSColor(srgbRed: 0.33, green: 0.38, blue: 0.46, alpha: 1)
        let path = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).path(in: tile).cgPath
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: NSColor.black.withAlphaComponent(0.3).cgColor)
        context.addPath(path)
        context.setFillColor(base.cgColor)
        context.fillPath()
        context.restoreGState()

        let letter = String(name.trimmed.first ?? "W").uppercased()
        let font = NSFont.systemFont(ofSize: 460, weight: .semibold)
        let text = NSAttributedString(string: letter, attributes: [
            .font: font,
            .foregroundColor: base.luminance > 0.6 ? NSColor.black.withAlphaComponent(0.8) : NSColor.white,
        ])
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let size = text.size()
        text.draw(at: NSPoint(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2 + 10))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    // MARK: .icns

    /// Every size a Mac app icon comes in, as PNGs in an `.icns` container.
    static func icns(from image: CGImage) -> Data? {
        let entries: [(type: String, size: Int)] = [
            ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
            ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512),
        ]
        var body = Data()
        var cache: [Int: Data] = [:]
        for entry in entries {
            guard let png = cache[entry.size] ?? png(image, size: entry.size) else { return nil }
            cache[entry.size] = png
            body.append(Data(entry.type.utf8))
            body.append(bigEndian(UInt32(png.count + 8)))
            body.append(png)
        }
        var data = Data("icns".utf8)
        data.append(bigEndian(UInt32(body.count + 8)))
        data.append(body)
        return data
    }

    static func png(_ image: CGImage, size: Int) -> Data? {
        let scaled: CGImage
        if image.width == size, image.height == size {
            scaled = image
        } else {
            guard let context = makeContext(size) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            guard let made = context.makeImage() else { return nil }
            scaled = made
        }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:])
    }

    // MARK: Looking at the source

    /// Whether the picture runs to all four edges with no see-through margin: a square icon that
    /// can be cropped to the tile.
    static func isOpaqueSquare(_ image: CGImage) -> Bool {
        guard abs(image.width - image.height) <= max(2, image.width / 50), let pixels = rgba(image, side: 32) else { return false }
        let side = 32
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * side + x) * 4 + 3] }
        let probes = [(0, 0), (side - 1, 0), (0, side - 1), (side - 1, side - 1), (side / 2, 0), (0, side / 2), (side - 1, side / 2), (side / 2, side - 1)]
        return probes.allSatisfy { alpha($0.0, $0.1) > 230 }
    }

    /// Average luminance of the picture's visible pixels, 0…1.
    static func averageLuminance(_ image: CGImage) -> CGFloat {
        guard let pixels = rgba(image, side: 32) else { return 0 }
        var total: CGFloat = 0, weight: CGFloat = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = CGFloat(pixels[i + 3]) / 255
            guard a > 0.1 else { continue }
            // Premultiplied: divide the alpha back out.
            let r = CGFloat(pixels[i]) / 255 / a, g = CGFloat(pixels[i + 1]) / 255 / a, b = CGFloat(pixels[i + 2]) / 255 / a
            total += (0.2126 * r + 0.7152 * g + 0.0722 * b) * a
            weight += a
        }
        return weight > 0 ? total / weight : 0
    }

    private static func rgba(_ image: CGImage, side: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    private static func makeContext(_ side: Int) -> CGContext? {
        CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
