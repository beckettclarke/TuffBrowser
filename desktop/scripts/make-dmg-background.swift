#!/usr/bin/env swift
// Draws the DMG window's background in the app's own style: flat and light, soft rounded cards
// under the two icons, a capsule arrow between them, the Tuff tile and a rounded title.
// It's light on purpose: Finder draws icon labels in black over a background picture, whatever
// the system appearance, so a dark background would leave "Tuff" and "Applications" unreadable.
// Writes a 1x and a 2x PNG; make-dmg.sh joins them into one HiDPI TIFF.
// The icon centres here must match the positions make-dmg.sh gives Finder (Layout below).
// Usage: swift scripts/make-dmg-background.swift <out-dir> [logo.svg]
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let logoPath = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "../branding/TuffBrowser Logo.svg"

enum Layout {
    static let size = CGSize(width: 660, height: 420)
    // Finder icon centres, measured from the top left (Finder's coordinates).
    static let app = CGPoint(x: 172, y: 206)
    static let applications = CGPoint(x: 488, y: 206)
    static let iconSize: CGFloat = 128
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha
    )
}

/// A rounded rectangle with continuous (squircle-like) corners, as SwiftUI's `.continuous` style.
func continuous(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let k: CGFloat = 1.28   // corner extent relative to the radius
    let c = min(radius * k, min(r.width, r.height) / 2)
    p.move(to: CGPoint(x: r.minX + c, y: r.minY))
    p.addLine(to: CGPoint(x: r.maxX - c, y: r.minY))
    p.addCurve(to: CGPoint(x: r.maxX, y: r.minY + c),
               control1: CGPoint(x: r.maxX - c * 0.36, y: r.minY), control2: CGPoint(x: r.maxX, y: r.minY + c * 0.36))
    p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - c))
    p.addCurve(to: CGPoint(x: r.maxX - c, y: r.maxY),
               control1: CGPoint(x: r.maxX, y: r.maxY - c * 0.36), control2: CGPoint(x: r.maxX - c * 0.36, y: r.maxY))
    p.addLine(to: CGPoint(x: r.minX + c, y: r.maxY))
    p.addCurve(to: CGPoint(x: r.minX, y: r.maxY - c),
               control1: CGPoint(x: r.minX + c * 0.36, y: r.maxY), control2: CGPoint(x: r.minX, y: r.maxY - c * 0.36))
    p.addLine(to: CGPoint(x: r.minX, y: r.minY + c))
    p.addCurve(to: CGPoint(x: r.minX + c, y: r.minY),
               control1: CGPoint(x: r.minX, y: r.minY + c * 0.36), control2: CGPoint(x: r.minX + c * 0.36, y: r.minY))
    p.closeSubpath()
    return p
}

guard let logo = NSImage(contentsOfFile: logoPath) else { fatalError("Couldn't read the logo at \(logoPath)") }

func render(scale: CGFloat) -> Data {
    let w = Int(Layout.size.width * scale), h = Int(Layout.size.height * scale)
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    // Work in points with the origin at the top left, like Finder.
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: 0, y: Layout.size.height)
    ctx.scaleBy(x: 1, y: -1)
    let mid = Layout.size.width / 2

    // A black frame around a light rounded card (the faintest hint of the default space tint).
    ctx.setFillColor(rgb(0x141414))
    ctx.fill(CGRect(origin: .zero, size: Layout.size))
    ctx.addPath(continuous(CGRect(origin: .zero, size: Layout.size).insetBy(dx: 12, dy: 12), 22))
    ctx.setFillColor(rgb(0xF3F5F5))
    ctx.fillPath()

    // Cards under each icon and its label, like the app's tiles.
    for centre in [Layout.app, Layout.applications] {
        let card = CGRect(x: centre.x - 92, y: centre.y - 86, width: 184, height: 190)
        ctx.addPath(continuous(card, 26))
        ctx.setFillColor(rgb(0x0E1A1C, 0.045))
        ctx.fillPath()
        ctx.addPath(continuous(card.insetBy(dx: 0.5, dy: 0.5), 25.5))
        ctx.setStrokeColor(rgb(0x0E1A1C, 0.07))
        ctx.setLineWidth(1)
        ctx.strokePath()
    }

    // Between them, a capsule with an arrow, like the app's pill buttons.
    let arrowY = Layout.app.y - 4
    let pill = CGRect(x: mid - 26, y: arrowY - 17, width: 52, height: 34)
    ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 17, cornerHeight: 17, transform: nil))
    ctx.setFillColor(rgb(0x0E1A1C, 0.07))
    ctx.fillPath()
    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: mid - 9, y: arrowY))
    arrow.addLine(to: CGPoint(x: mid + 9, y: arrowY))
    arrow.move(to: CGPoint(x: mid + 2.5, y: arrowY - 6.5))
    arrow.addLine(to: CGPoint(x: mid + 9, y: arrowY))
    arrow.addLine(to: CGPoint(x: mid + 2.5, y: arrowY + 6.5))
    ctx.addPath(arrow)
    ctx.setStrokeColor(rgb(0x0E1A1C, 0.55))
    ctx.setLineWidth(2.2)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    // Header: the app's tile (charcoal, white mark) beside a rounded title.
    func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    }
    let title = NSAttributedString(string: "Install Tuff", attributes: [
        .font: rounded(21, .semibold), .foregroundColor: NSColor(srgbRed: 0.055, green: 0.1, blue: 0.11, alpha: 0.92),
    ])
    let tileSize: CGFloat = 30, gap: CGFloat = 10
    let titleSize = title.size()
    let rowWidth = tileSize + gap + titleSize.width
    let tile = CGRect(x: mid - rowWidth / 2, y: 54 - tileSize / 2, width: tileSize, height: tileSize)
    ctx.addPath(continuous(tile, tileSize * 0.225))
    ctx.setFillColor(rgb(0x191919))
    ctx.fillPath()
    let markWidth = tileSize * 0.56
    let markHeight = markWidth * logo.size.height / logo.size.width
    let markRect = CGRect(x: tile.midX - markWidth / 2, y: tile.midY - markHeight / 2, width: markWidth, height: markHeight)
    if let cg = logo.cgImage(forProposedRect: nil, context: nil, hints: [.ctm: NSAffineTransform(transform: AffineTransform(scale: scale * 3))]) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: markRect.midY * 2)   // the mask draws upside down in a flipped context
        ctx.scaleBy(x: 1, y: -1)
        ctx.clip(to: markRect, mask: cg)
        ctx.setFillColor(rgb(0xFFFFFF))
        ctx.fill(markRect)
        ctx.restoreGState()
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    title.draw(at: CGPoint(x: tile.maxX + gap, y: tile.midY - titleSize.height / 2 - 0.5))
    let hint = NSAttributedString(string: "Drag Tuff onto Applications to install it", attributes: [
        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.055, green: 0.1, blue: 0.11, alpha: 0.5),
    ])
    let hintSize = hint.size()
    hint.draw(at: CGPoint(x: mid - hintSize.width / 2, y: 362 - hintSize.height / 2))
    NSGraphicsContext.restoreGraphicsState()

    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

try! render(scale: 1).write(to: URL(fileURLWithPath: "\(outDir)/background.png"))
try! render(scale: 2).write(to: URL(fileURLWithPath: "\(outDir)/background@2x.png"))
