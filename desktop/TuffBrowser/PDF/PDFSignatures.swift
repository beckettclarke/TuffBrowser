import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// The user's handwritten signature as a picture: drawn on Tuff's card or taken from an image,
/// placed on a page as a stamp annotation (moved by dragging, resized from its lower-right
/// corner), and written into the PDF with it. It is a picture of a signature, not a digital
/// (certificate) signature, and the UI never says otherwise.
///
/// The one kept for next time is AES-GCM sealed in `signature.sealed`, its key in `signature.key`
/// (`SealedFolder`, as passwords and the Sync sign-in are), and deliberately not in backups.
/// Nothing here is read until the user reaches for a signature.
enum SavedSignature {
    private static let fileName = "signature.sealed"
    private static let keyName = "signature.key"
    /// Tuff's Application Support folder (another one in tests).
    static var folder = Paths.appSupport
    private static var vault: SealedFolder { SealedFolder(folder: folder, keyName: keyName) }

    static var exists: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(fileName).path) }

    static func load() -> CGImage? {
        guard let data = vault.read(fileName), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil).flatMap(PDFSignature.normalized)
    }

    static func save(_ image: CGImage) {
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        vault.write(png, to: fileName)
    }

    /// Deletes it and its key.
    static func delete() {
        vault.remove(fileName)
        vault.remove(keyName)
    }
}

/// A signature on a page: draws its picture, here and (PDFKit turns the drawing into the
/// annotation's appearance) in the written file.
final class SignatureStamp: PDFAnnotation {
    let image: CGImage

    init(image: CGImage, bounds: CGRect) {
        self.image = image
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        shouldPrint = true
        modificationDate = Date()
    }

    required init?(coder: NSCoder) { nil }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        context.restoreGState()
    }
}

enum PDFSignature {
    static let ink = CGColor(srgbRed: 0.07, green: 0.1, blue: 0.27, alpha: 1)

    /// The picture as an sRGB bitmap with its alpha premultiplied: what PDFKit writes faithfully
    /// (other kinds came out black or cut off in the saved file). At most 1200 pixels wide.
    static func normalized(_ image: CGImage) -> CGImage? {
        let scale = min(1, 1200 / CGFloat(max(1, image.width)))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// A photo or scan of a signature: the paper made see-through (light pixels fade out), and
    /// cropped to the ink.
    static func fromPicture(_ image: CGImage) -> CGImage? {
        guard let base = normalized(image), let data = base.dataProvider?.data as Data? else { return nil }
        let width = base.width, height = base.height, stride = base.bytesPerRow
        var pixels = [UInt8](data)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let i = y * stride + x * 4
                let a = Double(pixels[i + 3]) / 255
                guard a > 0 else { continue }
                // Un-premultiply to read the colour's lightness.
                let r = Double(pixels[i]) / 255 / a, g = Double(pixels[i + 1]) / 255 / a, b = Double(pixels[i + 2]) / 255 / a
                let light = 0.299 * r + 0.587 * g + 0.114 * b
                // Paper (lighter than 0.8) goes; ink keeps its alpha, fading out towards the paper.
                let keep = max(0, min(1, (0.8 - light) / 0.35)) * a
                for c in 0..<3 { pixels[i + c] = UInt8(Double(pixels[i + c]) * keep / max(a, 0.001)) }
                pixels[i + 3] = UInt8(keep * 255)
                if keep > 0.1 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cleared = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let pad = 6
        // Rows are counted from the top in the pixel data, as `cropping(to:)` counts them.
        let crop = CGRect(x: max(0, minX - pad), y: max(0, minY - pad),
                          width: min(width, maxX + pad + 1) - max(0, minX - pad), height: min(height, maxY + pad + 1) - max(0, minY - pad))
        return cleared.cropping(to: crop).flatMap(normalized)
    }
}

/// The strokes drawn on the signature card.
@Observable
final class SignaturePadModel {
    var strokes: [[CGPoint]] = []
    static let size = CGSize(width: 340, height: 130)

    var isEmpty: Bool { strokes.allSatisfy { $0.count < 2 } }

    /// The strokes as a picture, cropped to the ink, at three times the card's size.
    func image() -> CGImage? {
        guard !isEmpty else { return nil }
        let scale: CGFloat = 3
        let width = Int(Self.size.width * scale), height = Int(Self.size.height * scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        // The pad counts down from the top; the bitmap up from the bottom.
        context.translateBy(x: 0, y: Self.size.height)
        context.scaleBy(x: 1, y: -1)
        context.setStrokeColor(PDFSignature.ink)
        context.setLineWidth(2.4)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        var bounds = CGRect.null
        for stroke in strokes where stroke.count > 1 {
            context.addLines(between: stroke)
            for point in stroke { bounds = bounds.union(CGRect(origin: point, size: .zero)) }
        }
        context.strokePath()
        guard let full = context.makeImage() else { return nil }
        let inset = bounds.insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: Self.size))
        let crop = CGRect(x: inset.minX * scale, y: inset.minY * scale, width: inset.width * scale, height: inset.height * scale).integral
        return full.cropping(to: crop) ?? full
    }
}

/// The pad on the card: drawn on with the mouse or trackpad.
struct SignaturePad: View {
    @Bindable var model: SignaturePadModel
    @State private var drawing = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Canvas { context, _ in
                var path = Path()
                for stroke in model.strokes where stroke.count > 1 {
                    path.addLines(stroke)
                }
                context.stroke(path, with: .color(Color(cgColor: PDFSignature.ink)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
            }
            .frame(width: SignaturePadModel.size.width, height: SignaturePadModel.size.height)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white))
            .overlay(alignment: .bottom) {
                Rectangle().fill(.black.opacity(0.18)).frame(height: 1).padding(.horizontal, 24).padding(.bottom, 28)
            }
            .overlay {
                if model.isEmpty {
                    Text("Sign here").font(.system(size: 13)).foregroundStyle(.black.opacity(0.3))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !drawing {
                            drawing = true
                            model.strokes.append([value.startLocation])
                        }
                        model.strokes[model.strokes.count - 1].append(value.location)
                    }
                    .onEnded { _ in drawing = false }
            )
            .accessibilityLabel(Text("Signature pad"))
            Button("Clear") { model.strokes = [] }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .disabled(model.isEmpty)
                .opacity(model.isEmpty ? 0.5 : 1)
        }
    }
}

/// A picture of the signature on the card, to check before placing it.
struct SignaturePreview: View {
    let image: CGImage

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: SignaturePadModel.size.width, maxHeight: SignaturePadModel.size.height)
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.white))
    }
}

extension PDFViewer {
    static let stampTypes: Set<String> = ["Stamp"]

    /// Every signature (stamp) in the document, page by page.
    func allSignatures() -> [PDFAnnotation] {
        guard let document else { return [] }
        return (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.annotations ?? []).filter { Self.stampTypes.contains($0.type ?? "") }
        }
    }

    /// The signature under a point in the view, topmost first.
    func signature(atViewPoint point: NSPoint) -> PDFAnnotation? {
        guard let page = view.page(for: point, nearest: false) else { return nil }
        let onPage = view.convert(point, to: page)
        return page.annotations.reversed().first { Self.stampTypes.contains($0.type ?? "") && $0.bounds.contains(onPage) }
    }

    /// Puts `image` on the page showing, in the middle of what's on screen of it, 160 points wide.
    @discardableResult
    func placeSignature(_ image: CGImage) -> PDFAnnotation? {
        guard let page = view.currentPage else { return nil }
        let box = page.bounds(for: .cropBox)
        let visible = view.convert(view.bounds, to: page).intersection(box)
        let center = visible.isNull || visible.isEmpty ? CGPoint(x: box.midX, y: box.midY) : CGPoint(x: visible.midX, y: visible.midY)
        let width = min(160, box.width * 0.6)
        let height = width * CGFloat(image.height) / CGFloat(max(1, image.width))
        let stamp = SignatureStamp(image: image, bounds: CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height))
        add([(stamp, page)], named: "Add Signature")
        return stamp
    }

    /// Moves or resizes a signature to `bounds` (already done while dragging: `from` is where it
    /// was), so Undo puts it back.
    func setSignatureBounds(_ stamp: PDFAnnotation, to bounds: CGRect, from old: CGRect? = nil) {
        guard let page = stamp.page else { return }
        let before = old ?? stamp.bounds
        guard before != bounds else { return }
        stamp.bounds = bounds
        changed([page], named: before.size == bounds.size ? "Move Signature" : "Resize Signature") {
            $0.setSignatureBounds(stamp, to: before)
        }
    }

    // MARK: The card

    /// The signature button: places the saved signature, or asks for one first.
    func signHere() {
        if let saved = SavedSignature.load() {
            whenMarkingAllowed { [weak self] in self?.placeSignature(saved) }
        } else {
            drawSignature()
        }
    }

    private var isPrivate: Bool { tab?.browser?.isPrivate ?? false }

    /// The checkbox on the signature cards: ticked by default, except in Incognito, where a new
    /// signature is only kept when the user ticks it.
    private var keepTitle: String { "Keep it on this Mac for next time" }

    func drawSignature() {
        let pad = SignaturePadModel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.ask(Prompt(
                symbol: "signature",
                title: "Draw your signature",
                message: "Sign with the mouse or trackpad. It goes on the page as a picture of your handwriting.",
                confirmTitle: "Place",
                accessory: AnyView(SignaturePad(model: pad)),
                checkbox: keepTitle,
                checked: !isPrivate
            ))
            guard result.confirmed, let image = pad.image().flatMap(PDFSignature.normalized) else { return }
            self.use(image, keep: result.checked)
        }
    }

    func pickSignaturePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "Pick a picture of your signature on plain paper. The paper is made see-through."
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let picture = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let image = PDFSignature.fromPicture(picture) else {
                self.tab?.browser?.show(Toast(symbol: "exclamationmark.triangle.fill", text: "No signature found in that picture"))
                return
            }
            Task { @MainActor in
                let result = await self.ask(Prompt(
                    symbol: "signature",
                    title: "Use this signature?",
                    message: "It goes on the page as a picture.",
                    confirmTitle: "Place",
                    accessory: AnyView(SignaturePreview(image: image)),
                    checkbox: self.keepTitle,
                    checked: !self.isPrivate
                ))
                guard result.confirmed else { return }
                self.use(image, keep: result.checked)
            }
        }
    }

    private func use(_ image: CGImage, keep: Bool) {
        if keep { SavedSignature.save(image) }
        whenMarkingAllowed { [weak self] in self?.placeSignature(image) }
    }

    func deleteSavedSignature() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.ask(Prompt(
                symbol: "trash",
                title: "Delete your saved signature?",
                message: "It’s removed from this Mac. Signatures already placed in PDFs stay where they are.",
                confirmTitle: "Delete",
                destructive: true
            ))
            guard result.confirmed else { return }
            SavedSignature.delete()
            self.signatureGeneration += 1
        }
    }
}

/// The signature dropdown off the PDF toolbar.
struct PDFSignatureMenu: View {
    let viewer: PDFViewer

    var body: some View {
        let _ = viewer.signatureGeneration
        let saved = SavedSignature.exists ? SavedSignature.load() : nil
        VStack(alignment: .leading, spacing: 1) {
            if let saved {
                Button {
                    run { viewer.whenMarkingAllowed { viewer.placeSignature(saved) } }
                } label: {
                    SignaturePreview(image: saved)
                        .frame(height: 70)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle(scale: 0.97))
                .help("Place Signature")
                .padding(4)
                MenuRow(symbol: "signature", title: "Place Signature") { run { viewer.whenMarkingAllowed { viewer.placeSignature(saved) } } }
            }
            MenuRow(symbol: "scribble", title: saved == nil ? "Draw Signature…" : "Draw a New Signature…") { run { viewer.drawSignature() } }
            MenuRow(symbol: "photo", title: "Use a Picture…") { run { viewer.pickSignaturePicture() } }
            if saved != nil {
                MenuRow(symbol: "trash", title: "Delete Saved Signature…") { run { viewer.deleteSavedSignature() } }
            }
            MenuDivider()
            Text("A picture of your handwriting, not a certified digital signature. A saved one stays on this Mac, encrypted, and isn’t put in backups.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
        }
    }

    private func run(_ action: @escaping () -> Void) {
        viewer.dropdown = nil
        DispatchQueue.main.async(execute: action)
    }
}
