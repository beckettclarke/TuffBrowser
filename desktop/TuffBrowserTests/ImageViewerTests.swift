import ImageIO
import PDFKit
import UniformTypeIdentifiers
import XCTest
@testable import Tuff

/// The image viewer's pieces that don't need a window: which responses it takes over, what it
/// reads from a file, its colours and backdrop, turning, picking, searching and cropping.
final class ImageViewerTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImageViewerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    /// An image from rows of RGBA pixels, top row first.
    private func image(_ rows: [[(UInt8, UInt8, UInt8, UInt8)]]) -> CGImage {
        let height = rows.count, width = rows[0].count
        var bytes: [UInt8] = []
        for row in rows { for p in row { bytes += [p.0, p.1, p.2, p.3] } }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func filled(_ width: Int, _ height: Int, _ pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> CGImage {
        image((0..<height).map { y in (0..<width).map { x in pixel(x, y) } })
    }

    @discardableResult
    private func write(_ images: [CGImage], name: String, type: UTType, properties: [CFString: Any] = [:],
                       frameProperties: [[CFString: Any]] = []) -> URL {
        let url = folder.appendingPathComponent(name)
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil)!
        CGImageDestinationSetProperties(destination, properties as CFDictionary)
        for (i, image) in images.enumerated() {
            CGImageDestinationAddImage(destination, image, (frameProperties.indices.contains(i) ? frameProperties[i] : [:]) as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func response(_ url: String, mime: String?, filename: String? = nil) -> URLResponse {
        var headers: [String: String] = [:]
        if let mime { headers["Content-Type"] = mime }
        if let filename { headers["Content-Disposition"] = "inline; filename=\"\(filename)\"" }
        if url.hasPrefix("http") {
            return HTTPURLResponse(url: URL(string: url)!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        return URLResponse(url: URL(string: url)!, mimeType: mime, expectedContentLength: 10, textEncodingName: nil)
    }

    // MARK: Which responses the viewer takes

    func testPicturesOpenInTheViewerButSVGAndDataURLsDont() {
        XCTAssertEqual(DocumentFormat.of(response("https://a.test/cat.png", mime: "image/png")), .image)
        XCTAssertEqual(DocumentFormat.of(response("https://a.test/cat", mime: "image/webp")), .image)
        XCTAssertEqual(DocumentFormat.of(response("https://a.test/cat.avif", mime: "image/avif")), .image)
        XCTAssertNil(DocumentFormat.of(response("https://a.test/logo.svg", mime: "image/svg+xml")))
        XCTAssertNil(DocumentFormat.of(response("data:image/png;base64,AAAA", mime: "image/png")))
        // "Some bytes": the address decides, but a zip is never a picture.
        XCTAssertEqual(DocumentFormat.of(response("https://a.test/raw.jpg", mime: "application/octet-stream")), .image)
        XCTAssertNil(DocumentFormat.of(response("https://a.test/raw.jpg", mime: "application/zip")))
        XCTAssertEqual(DocumentFormat.of(response("https://a.test/file.pdf", mime: "application/pdf")), .pdf)
        XCTAssertTrue(DocumentFormat.image.isImage)
        XCTAssertFalse(DocumentFormat.pdf.isImage)
        XCTAssertEqual(DocumentFormat.of(file: URL(fileURLWithPath: "/tmp/a.heic")), .image)
    }

    // MARK: Reading a file

    func testReadsCameraDetailsLocationAndTurnsByTheEXIFOrientation() throws {
        // Stored 40 × 20, marked "turn a quarter" (6): it shows 20 wide, 40 tall.
        let stored = filled(40, 20) { x, _ in x < 20 ? (255, 0, 0, 255) : (0, 0, 255, 255) }
        let url = write([stored], name: "photo.jpg", type: .jpeg, frameProperties: [[
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 15 Pro"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifExposureTime: 1.0 / 250, kCGImagePropertyExifFNumber: 1.8,
                kCGImagePropertyExifISOSpeedRatings: [100], kCGImagePropertyExifFocalLength: 6.8,
                kCGImagePropertyExifFocalLenIn35mmFilm: 24, kCGImagePropertyExifDateTimeOriginal: "2026:12:03 14:22:10",
                kCGImagePropertyExifOffsetTimeOriginal: "-05:00",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 43.65, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 79.38, kCGImagePropertyGPSLongitudeRef: "W",
            ],
        ]])
        let document = try XCTUnwrap(ImageDocument(file: url))
        let info = document.info
        XCTAssertEqual(info.pixelWidth, 20)
        XCTAssertEqual(info.pixelHeight, 40)
        XCTAssertEqual(info.formatName, "JPEG")
        XCTAssertEqual(info.camera, "Apple iPhone 15 Pro")
        XCTAssertEqual(info.exposure, "1/250 s · ƒ/1.8 · ISO 100")
        XCTAssertEqual(info.focal, "6.8 mm (24 mm equivalent)")
        XCTAssertEqual(info.aspectRatio, "1:2")
        XCTAssertEqual(info.latitude ?? 0, 43.65, accuracy: 0.0001)
        XCTAssertEqual(info.longitude ?? 0, -79.38, accuracy: 0.0001)
        XCTAssertEqual(info.coordinates, "43.65000° N, 79.38000° W")
        XCTAssertEqual(info.dateTaken, ISO8601DateFormatter().date(from: "2026-12-03T19:22:10Z"))
        XCTAssertFalse(document.isAnimated)

        let shown = try XCTUnwrap(document.displayImage())
        XCTAssertEqual(shown.width, 20)
        XCTAssertEqual(shown.height, 40)
    }

    func testOutOfRangeMetadataLeavesOtherCameraDetailsIntact() throws {
        let taken = "2026:12:03 14:22:10"
        let info = ImageInfo(properties: [
            kCGImagePropertyPixelWidth: Int(UInt32.max), kCGImagePropertyPixelHeight: Int(UInt32.max),
            kCGImagePropertyDPIWidth: Double.greatestFiniteMagnitude,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: taken,
                kCGImagePropertyExifOffsetTimeOriginal: "\(Int.max):00",
                kCGImagePropertyExifExposureTime: Double.leastNormalMagnitude,
                kCGImagePropertyExifISOSpeedRatings: [100],
            ] as [CFString: Any],
        ], typeIdentifier: nil, fileSize: nil, frameCount: 1, duration: nil)
        XCTAssertNil(info.dpi)
        XCTAssertEqual(info.exposure, "ISO 100")
        XCTAssertEqual(info.dateTaken, try XCTUnwrap(ImageInfo.exifDate(taken, offset: nil)))
        XCTAssertEqual(ImageInfo.exifDate(taken, offset: "+00:\(Int.max)"), info.dateTaken)
        XCTAssertEqual(ImageInfo.exifDate(taken, offset: "-00:30"), ISO8601DateFormatter().date(from: "2026-12-03T14:52:10Z"))
        XCTAssertTrue(info.megapixels.hasSuffix(" MP"))
        XCTAssertEqual(ImageDocument.displayDelay(.infinity), 0.1)
        XCTAssertEqual(ImageDocument.displayDelay(.nan), 0.1)
    }

    func testAnimationTimingAndStillsWithSeveralImages() throws {
        let frames = (0..<3).map { i in filled(4, 4) { _, _ in (UInt8(i * 80), 0, 0, 255) } }
        let gif = write(frames, name: "a.gif", type: .gif,
                        properties: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]],
                        frameProperties: [0.2, 0.01, 0.5].map { [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: $0]] })
        let animated = try XCTUnwrap(ImageDocument(file: gif))
        XCTAssertTrue(animated.isAnimated)
        XCTAssertEqual(animated.info.frameCount, 3)
        // Under 20 ms plays at 100 ms, as in browsers.
        XCTAssertEqual(animated.frameDelays.count, 3)
        XCTAssertEqual(animated.frameDelays[0], 0.2, accuracy: 0.001)
        XCTAssertEqual(animated.frameDelays[1], 0.1, accuracy: 0.001)
        XCTAssertEqual(animated.info.duration ?? 0, 0.8, accuracy: 0.01)
        XCTAssertNotNil(animated.frame(2))

        // A two-page TIFF has no timings: one picture, not an animation.
        let tiff = write(frames.prefix(2).map { $0 }, name: "pages.tiff", type: .tiff)
        let still = try XCTUnwrap(ImageDocument(file: tiff))
        XCTAssertFalse(still.isAnimated)
        XCTAssertEqual(still.info.frameCount, 1)
    }

    func testRejectsWhatIsntAPicture() throws {
        let url = folder.appendingPathComponent("fake.png")
        try Data("not a picture".utf8).write(to: url)
        XCTAssertNil(ImageDocument(file: url))
    }

    func testHugePicturesAreShownScaledDown() {
        XCTAssertEqual(ImageDocument.displayScale(width: 4000, height: 3000), 1)
        let scale = ImageDocument.displayScale(width: 12000, height: 9000)
        XCTAssertLessThan(scale, 1)
        XCTAssertLessThanOrEqual(12000 * 9000 * scale * scale, CGFloat(ImageDocument.maxDisplayPixels) * 1.001)
        // A long strip: its long side stays within what the GPU can hold.
        XCTAssertLessThanOrEqual(40000 * ImageDocument.displayScale(width: 40000, height: 200), CGFloat(ImageDocument.maxDisplaySide))
    }

    /// Copy and "Download as Shown" make their PNG from the file: the true size even past the
    /// display limits, EXIF orientation applied, then the viewer's own turn.
    func testShownPNGIsFullSizeAndTurned() throws {
        // A strip longer than the display limit: shown scaled down, saved in full.
        let wide = filled(ImageDocument.maxDisplaySide + 100, 2) { x, _ in (UInt8(x & 255), 0, 0, 255) }
        let wideURL = write([wide], name: "wide.png", type: .png)
        let document = try XCTUnwrap(ImageDocument(file: wideURL))
        XCTAssertLessThan(try XCTUnwrap(document.displayImage()).width, wide.width)
        let full = try XCTUnwrap(ImageDocument.png(from: try Data(contentsOf: wideURL), index: 0, animated: false, orientation: ImageOrientation()))
        let fullImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(full as CFData, nil)), 0, nil))
        XCTAssertEqual(fullImage.width, wide.width)
        XCTAssertEqual(fullImage.height, 2)

        // Stored 40×20, tagged "turn 90° clockwise" (shows 20×40), then turned once more: 40×20.
        let photo = filled(40, 20) { _, _ in (10, 200, 10, 255) }
        let photoURL = write([photo], name: "photo.jpg", type: .jpeg, frameProperties: [[kCGImagePropertyOrientation: 6]])
        var turn = ImageOrientation()
        let upright = try XCTUnwrap(ImageDocument.png(from: try Data(contentsOf: photoURL), index: 0, animated: false, orientation: turn))
        let uprightImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(upright as CFData, nil)), 0, nil))
        XCTAssertEqual([uprightImage.width, uprightImage.height], [20, 40])
        turn.rotate(clockwise: true)
        let turned = try XCTUnwrap(ImageDocument.png(from: try Data(contentsOf: photoURL), index: 0, animated: false, orientation: turn))
        let turnedImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(turned as CFData, nil)), 0, nil))
        XCTAssertEqual([turnedImage.width, turnedImage.height], [40, 20])
    }

    // MARK: Colours and backdrop

    func testKeyColoursFindTheMainColoursAndTheirShares() throws {
        let picture = filled(40, 40) { x, _ in x < 30 ? (230, 30, 30, 255) : (20, 60, 220, 255) }
        let appearance = ImageAnalysisMath.appearance(of: picture)
        let colors = appearance.keyColors
        XCTAssertEqual(colors.count, 2, "\(colors.map(\.hex))")
        XCTAssertGreaterThan(colors[0].red, 0.8)
        XCTAssertGreaterThan(colors[1].blue, 0.8)
        XCTAssertEqual(colors[0].share, 0.75, accuracy: 0.05)
    }

    func testEdgeOfASeeThroughPictureIsWhatItDraws() {
        // A black disc on nothing: its edge is clear, so what counts is the black.
        let logo = filled(40, 40) { x, y in
            hypot(Double(x) - 19.5, Double(y) - 19.5) < 12 ? (0, 0, 0, 255) : (0, 0, 0, 0)
        }
        let appearance = ImageAnalysisMath.appearance(of: logo)
        XCTAssertLessThan(appearance.edgeLuminance, 0.05)
        XCTAssertEqual(appearance.keyColors.first?.hex, "#000000")

        let framed = filled(40, 40) { x, y in x == 0 || y == 0 || x == 39 || y == 39 ? (255, 255, 255, 255) : (0, 0, 0, 255) }
        XCTAssertGreaterThan(ImageAnalysisMath.appearance(of: framed).edgeLuminance, 0.95)
    }

    func testBackdropStandsApartFromThePicturesEdge() {
        // Dark mode: a black picture lifts the backdrop; an ordinary one gets a deep shade.
        let black = BackdropTone.make(averageLuminance: 0.02, edgeLuminance: 0, dark: true)
        XCTAssertTrue(black.towardsWhite)
        XCTAssertGreaterThanOrEqual(black.target, 0.3)
        let photo = BackdropTone.make(averageLuminance: 0.45, edgeLuminance: 0.45, dark: true)
        XCTAssertFalse(photo.towardsWhite)
        XCTAssertLessThanOrEqual(photo.target, 0.14)

        // Light mode: a white picture greys the backdrop; an ordinary one gets a pale wash.
        let white = BackdropTone.make(averageLuminance: 0.98, edgeLuminance: 1, dark: false)
        XCTAssertFalse(white.towardsWhite)
        XCTAssertLessThanOrEqual(white.target, 0.66)
        let lightPhoto = BackdropTone.make(averageLuminance: 0.45, edgeLuminance: 0.45, dark: false)
        XCTAssertTrue(lightPhoto.towardsWhite)
        XCTAssertGreaterThanOrEqual(lightPhoto.target, 0.86)

        // Every case leaves a clear gap between the edge and the backdrop.
        for dark in [true, false] {
            for edge in stride(from: 0.0, through: 1.0, by: 0.05) {
                let tone = BackdropTone.make(averageLuminance: 0.5, edgeLuminance: edge, dark: dark)
                XCTAssertGreaterThanOrEqual(abs(tone.target - edge), 0.12, "edge \(edge) dark \(dark)")
                XCTAssertLessThanOrEqual(tone.amount, 0.96)
            }
        }
    }

    func testBlurredBackdropIsMade() throws {
        let picture = filled(64, 48) { x, _ in x < 32 ? (255, 140, 0, 255) : (40, 0, 120, 255) }
        let blurred = try XCTUnwrap(ImageBackdrop.blurred(picture))
        XCTAssertGreaterThan(blurred.width, 0)
        XCTAssertNotNil(ImageAnalysisMath.averageLuminance(of: blurred))
    }

    // MARK: Turning and picking

    func testTurningAndFlipping() throws {
        // [red | blue], one row.
        let picture = image([[(255, 0, 0, 255), (0, 0, 255, 255)]])
        func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> String {
            let c = PixelSample.read(image, x: x, y: y)!
            return c.r > 0.5 ? "red" : c.b > 0.5 ? "blue" : "?"
        }
        XCTAssertEqual(pixel(picture, 0, 0), "red")

        var turn = ImageOrientation()
        turn.rotate(clockwise: true)
        let turned = try XCTUnwrap(turn.apply(to: picture))
        XCTAssertEqual(turned.width, 1)
        XCTAssertEqual(turned.height, 2)
        // A clockwise turn takes the left side to the top.
        XCTAssertEqual(pixel(turned, 0, 0), "red")
        XCTAssertEqual(pixel(turned, 0, 1), "blue")

        var flip = ImageOrientation()
        flip.flip(horizontal: true)
        let flipped = try XCTUnwrap(flip.apply(to: picture))
        XCTAssertEqual(pixel(flipped, 0, 0), "blue")

        // Once mirrored, "clockwise" still turns what is on screen clockwise.
        flip.rotate(clockwise: true)
        let both = try XCTUnwrap(flip.apply(to: picture))
        XCTAssertEqual(pixel(both, 0, 0), "blue")
        XCTAssertEqual(pixel(both, 0, 1), "red")

        XCTAssertTrue(ImageOrientation().isIdentity)
    }

    func testPickingAColour() throws {
        let picture = image([
            [(255, 0, 0, 255), (0, 255, 0, 255)],
            [(0, 0, 255, 255), (0, 0, 0, 0)],
        ])
        let top = try XCTUnwrap(PixelSample.read(picture, x: 1, y: 0))
        XCTAssertEqual(top.g, 1, accuracy: 0.01)
        let bottom = try XCTUnwrap(PixelSample.read(picture, x: 0, y: 1))
        XCTAssertEqual(bottom.b, 1, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(PixelSample.read(picture, x: 1, y: 1)).a, 0)
        XCTAssertNil(PixelSample.read(picture, x: 2, y: 0))
        XCTAssertEqual(PixelSample(x: 0, y: 0, red: 1, green: 0.5, blue: 0, alpha: 1).hex, "#FF8000")
    }

    // MARK: Printing

    /// The paper turns to suit the picture, the picture fits the printable area, and no more
    /// pixels go to the printer than it has or than 300 per inch.
    func testPrintLayout() {
        let info = NSPrintInfo()
        info.paperSize = CGSize(width: 612, height: 792)
        info.orientation = .portrait
        info.leftMargin = 36; info.rightMargin = 36; info.topMargin = 36; info.bottomMargin = 36

        let wide = ImagePrintLayout(imageSize: CGSize(width: 8000, height: 4000), printInfo: info)
        XCTAssertTrue(wide.landscape)
        XCTAssertEqual(wide.pointSize, CGSize(width: 720, height: 360))
        XCTAssertEqual(wide.pixelSize, CGSize(width: 3000, height: 1500))

        let tall = ImagePrintLayout(imageSize: CGSize(width: 300, height: 600), printInfo: info)
        XCTAssertFalse(tall.landscape)
        XCTAssertEqual(tall.pointSize, CGSize(width: 360, height: 720))
        XCTAssertEqual(tall.pixelSize, CGSize(width: 300, height: 600), "a small picture keeps its own pixels")

        tall.apply(to: info)
        XCTAssertEqual(info.orientation, .portrait)
        XCTAssertEqual(info.horizontalPagination, .fit)
    }

    /// What prints is what is on screen: turned (and scaled down when asked).
    func testPrintImageIsTurnedAsShown() throws {
        let red: (UInt8, UInt8, UInt8, UInt8) = (255, 0, 0, 255)
        let blue: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 255, 255)
        // Left half red, right half blue, 40×20.
        let url = write([filled(40, 20) { x, _ in x < 20 ? red : blue }], name: "print.png", type: .png)
        let data = try Data(contentsOf: url)
        var orientation = ImageOrientation()
        orientation.rotate(clockwise: true)
        let turned = try XCTUnwrap(ImageDocument.printImage(from: data, index: 0, animated: false, orientation: orientation, maxPixels: CGSize(width: 1000, height: 1000)))
        XCTAssertEqual(turned.width, 20)
        XCTAssertEqual(turned.height, 40)
        // Turned clockwise, the red left half is on top.
        let top = try XCTUnwrap(PixelSample.read(turned, x: 10, y: 2))
        let bottom = try XCTUnwrap(PixelSample.read(turned, x: 10, y: 37))
        XCTAssertGreaterThan(top.r, 0.9)
        XCTAssertGreaterThan(bottom.b, 0.9)

        let small = try XCTUnwrap(ImageDocument.printImage(from: data, index: 0, animated: false, orientation: ImageOrientation(), maxPixels: CGSize(width: 10, height: 5)))
        XCTAssertEqual(small.width, 10)
        XCTAssertEqual(small.height, 5)
    }

    // MARK: Search and markup

    func testGoogleLensGetsTheAddressAndNothingElse() throws {
        let lens = try XCTUnwrap(ReverseImageSearch.googleLens(for: URL(string: "https://a.test/x.png?a=1&b=c+d")!))
        let parts = try XCTUnwrap(URLComponents(url: lens, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.host, "lens.google.com")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "url" }?.value, "https://a.test/x.png?a=1&b=c+d")
        XCTAssertNil(ReverseImageSearch.googleLens(for: URL(fileURLWithPath: "/tmp/x.png")))
    }

    func testMarkupCropsToTheChosenPart() throws {
        let picture = filled(100, 50) { x, _ in x < 50 ? (255, 0, 0, 255) : (0, 0, 255, 255) }
        let session = ScreenshotSession(image: picture, pointSize: CGSize(width: 50, height: 25), mode: .visible, title: "cat.webp", accent: .systemBlue)
        session.markupName = "cat.webp"
        XCTAssertEqual(session.filename, "cat (edited).png")
        XCTAssertEqual(session.outputSize, CGSize(width: 100, height: 50))

        // Points are half pixels here: 20 × 10 points from (30, 5) is 40 × 20 pixels, all blue.
        session.crop = CGRect(x: 30, y: 5, width: 20, height: 10)
        XCTAssertEqual(session.outputSize, CGSize(width: 40, height: 20))
        let rendered = try XCTUnwrap(session.render()?.cgImage)
        XCTAssertEqual(rendered.width, 40)
        XCTAssertEqual(rendered.height, 20)
        XCTAssertGreaterThan(try XCTUnwrap(PixelSample.read(rendered, x: 0, y: 0)).b, 0.9)

        // A crop running off the picture is cut to it.
        session.crop = CGRect(x: 40, y: 20, width: 100, height: 100)
        XCTAssertEqual(session.outputSize, CGSize(width: 20, height: 10))
    }

    // MARK: Snapshots for extensions

    func testImageViewerSnapshotShowsPictureRightSideUpAndHonorsClip() throws {
        let red: (UInt8, UInt8, UInt8, UInt8) = (255, 0, 0, 255)
        let blue: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 255, 255)
        // Top half red, bottom half blue, 200×200.
        let file = write([filled(200, 200) { _, y in y < 100 ? red : blue }], name: "split.png", type: .png)
        let viewer = PDFViewer(url: file, filename: "split.png", format: .image, tab: nil)
        let opened = expectation(description: "image opens")
        viewer.open(file: file) { opened.fulfill() }
        wait(for: [opened], timeout: 5)

        let fullDone = expectation(description: "full snapshot")
        var fullImage: NSImage?
        viewer.snapshot(viewport: CGSize(width: 400, height: 300), scale: 1) {
            fullImage = $0
            fullDone.fulfill()
        }
        wait(for: [fullDone], timeout: 5)

        let rendered = try XCTUnwrap(fullImage)
        XCTAssertEqual(rendered.size, CGSize(width: 400, height: 300))
        let cg = try XCTUnwrap(rendered.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(cg.width, 400)
        XCTAssertEqual(cg.height, 300)
        // Centered 200×200 picture sits at x: 100..<300, y: 50..<250 (top-down):
        // y=90 is in the red top half, y=210 is in the blue bottom half.
        let topPixel = try XCTUnwrap(PixelSample.read(cg, x: 200, y: 90))
        let bottomPixel = try XCTUnwrap(PixelSample.read(cg, x: 200, y: 210))
        XCTAssertGreaterThan(topPixel.r, 0.9)
        XCTAssertLessThan(topPixel.b, 0.1)
        XCTAssertGreaterThan(bottomPixel.b, 0.9)
        XCTAssertLessThan(bottomPixel.r, 0.1)

        // Clipped to the lower (blue) half in top-down viewport coordinates.
        let clipDone = expectation(description: "clipped snapshot")
        var clippedImage: NSImage?
        viewer.snapshot(viewport: CGSize(width: 400, height: 300), rect: CGRect(x: 150, y: 160, width: 100, height: 80), scale: 1) {
            clippedImage = $0
            clipDone.fulfill()
        }
        wait(for: [clipDone], timeout: 5)

        let clipped = try XCTUnwrap(clippedImage)
        XCTAssertEqual(clipped.size, CGSize(width: 100, height: 80))
        let clippedCG = try XCTUnwrap(clipped.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let clipCenter = try XCTUnwrap(PixelSample.read(clippedCG, x: 50, y: 40))
        XCTAssertGreaterThan(clipCenter.b, 0.9)
        XCTAssertLessThan(clipCenter.r, 0.1)

        // Scaled to a requested snapshotWidth.
        let widthDone = expectation(description: "scaled width snapshot")
        var scaledImage: NSImage?
        viewer.snapshot(viewport: CGSize(width: 400, height: 300), scale: 1, snapshotWidth: 200) {
            scaledImage = $0
            widthDone.fulfill()
        }
        wait(for: [widthDone], timeout: 5)
        XCTAssertEqual(scaledImage?.size, CGSize(width: 200, height: 150))

        viewer.close()
    }

    func testPDFViewerSnapshotRendersPageRightSideUp() throws {
        let file = folder.appendingPathComponent("sample.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let pdfContext = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &box, nil))
        pdfContext.beginPDFPage(nil)
        // PDF space is bottom-up: y 100..200 is the top half (green), y 0..100 is the bottom half (red).
        pdfContext.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        pdfContext.fill(CGRect(x: 0, y: 100, width: 200, height: 100))
        pdfContext.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        pdfContext.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        pdfContext.endPDFPage()
        pdfContext.closePDF()

        let viewer = PDFViewer(url: file, filename: "sample.pdf", format: .pdf, tab: nil)
        let opened = expectation(description: "pdf opens")
        viewer.open(file: file) { opened.fulfill() }
        wait(for: [opened], timeout: 5)

        let done = expectation(description: "pdf snapshot")
        var shot: NSImage?
        viewer.snapshot(viewport: CGSize(width: 300, height: 300), scale: 1) {
            shot = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let rendered = try XCTUnwrap(shot)
        XCTAssertEqual(rendered.size, CGSize(width: 300, height: 300))
        let cg = try XCTUnwrap(rendered.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let topPixel = try XCTUnwrap(PixelSample.read(cg, x: 150, y: 80))
        let bottomPixel = try XCTUnwrap(PixelSample.read(cg, x: 150, y: 220))
        XCTAssertGreaterThan(topPixel.g, 0.9)
        XCTAssertLessThan(topPixel.r, 0.1)
        XCTAssertGreaterThan(bottomPixel.r, 0.9)
        XCTAssertLessThan(bottomPixel.g, 0.1)

        viewer.close()
    }
}
