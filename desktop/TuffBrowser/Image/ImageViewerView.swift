import SwiftUI

/// An image in a tab: the picture over a blurred, toned copy of itself, with floating controls
/// that fade while the pointer rests, an inspector on the right, and (for an animation) a
/// playback bar.
struct ImageViewerView: View {
    @Environment(BrowserState.self) private var state
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    let viewer: PDFViewer
    let image: ImageViewer

    var body: some View {
        let palette = PDFPalette(tint: state.currentTint, dark: scheme == .dark)
        let ready = viewer.isReady
        let animate = settings.animationsEnabled
        HStack(spacing: 0) {
            ImageCanvasHost(viewer: image)
                .opacity(ready ? 1 : 0)
                .allowsHitTesting(ready)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                // The controls float over the picture and take no room of their own: overlays
                // never widen what they sit on.
                .overlay {
                    if !ready {
                        PDFStatusView(viewer: viewer)
                            .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    } else {
                        chrome(palette)
                    }
                }
                .clipped()

            if image.inspectorVisible, ready, let info = image.info {
                ImageInspector(image: image, info: info, palette: palette)
                    .frame(width: 280)
                    .padding(.vertical, 10)
                    .padding(.trailing, 10)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(ImageBackdropView(image: image, palette: palette, dark: scheme == .dark))
        .overlayPreferenceValue(ImageDropdownAnchorKey.self) { anchors in
            ImageDropdownLayer(image: image, anchors: anchors, palette: palette)
        }
        .animation(animate ? Motion.snappy : nil, value: image.inspectorVisible)
        .animation(animate ? Motion.snappy : nil, value: image.dropdown)
        .animation(animate ? Motion.quick : nil, value: image.tool)
    }

    private func chrome(_ palette: PDFPalette) -> some View {
        let visible = image.chromeVisible
        return ZStack {
            ImageToolbar(image: image, palette: palette)
                .padding(.top, 10)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .opacity(visible ? 1 : 0)
                .offset(y: visible ? 0 : -10)
                .allowsHitTesting(visible)

            if image.tool == .picker {
                PickerReadout(image: image, palette: palette)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .transition(.opacity)
            }

            if image.tool == .liveText {
                LiveTextStatus(state: image.liveText, palette: palette)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .transition(.opacity)
            }

            MinimapSlot(image: image, palette: palette)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .opacity(visible ? 1 : 0)
                .allowsHitTesting(visible)

            if image.isAnimated {
                PlaybackBar(image: image, palette: palette)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .opacity(visible || !image.playing ? 1 : 0)
                    .offset(y: visible || !image.playing ? 0 : 10)
                    .allowsHitTesting(visible || !image.playing)
            }
        }
    }
}

// MARK: - Backdrop

/// The picture blurred out of recognition, toned towards a lightness that stands apart from the
/// picture's edge (`BackdropTone`), over the viewer's own colour until it is ready.
private struct ImageBackdropView: View {
    let image: ImageViewer
    let palette: PDFPalette
    let dark: Bool

    var body: some View {
        ZStack {
            Color(nsColor: palette.canvas)
            if let backdrop = image.backdrop, let appearance = image.appearance {
                let tone = BackdropTone.make(
                    averageLuminance: appearance.backdropLuminance ?? appearance.averageLuminance,
                    edgeLuminance: appearance.edgeLuminance, dark: dark
                )
                Image(nsImage: backdrop)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay(tone.towardsWhite ? Color.white.opacity(tone.amount) : Color.black.opacity(tone.amount))
                    .transition(.opacity)
            }
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

// MARK: - Toolbar

/// The floating bar: what the picture is, zoom, turning, tools, and taking it elsewhere.
private struct ImageToolbar: View {
    let image: ImageViewer
    let palette: PDFPalette

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(identity: true)
            bar(identity: false)
        }
        .onHover { image.chromeHeld = $0 }
    }

    private func bar(identity: Bool) -> some View {
        HStack(spacing: 2) {
            if identity {
                Identity(image: image)
                    .padding(.leading, 8)
                    .padding(.trailing, 4)
                PillDivider()
            }
            IconButton(symbol: "minus.magnifyingglass", size: 13, help: "Zoom Out  −") { image.zoomOut() }
            ImageDropdownButton(image: image, kind: .zoom) {
                HStack(spacing: 4) {
                    Text(image.zoomLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(0.7)
                }
                .frame(width: 64, height: 26)
                .background(Capsule().fill(.primary.opacity(0.08)))
            }
            .help("Zoom")
            IconButton(symbol: "plus.magnifyingglass", size: 13, help: "Zoom In  +") { image.zoomIn() }
            PillDivider()
            IconButton(symbol: "rotate.left", size: 13, help: "Rotate Left  ⇧R") { image.rotate(clockwise: false) }
            IconButton(symbol: "rotate.right", size: 13, help: "Rotate Right  R") { image.rotate(clockwise: true) }
            PillDivider()
            if ImageViewer.liveTextSupported {
                ToolToggle(symbol: "text.viewfinder", on: image.tool == .liveText, help: "Live Text: select text in the picture  T") {
                    image.setTool(.liveText)
                }
            }
            ToolToggle(symbol: "eyedropper", on: image.tool == .picker, help: "Pick a Colour  C") { image.setTool(.picker) }
            IconButton(symbol: "pencil.tip.crop.circle", size: 13.5, help: "Markup and Crop  M", disabled: !image.fullReady) { image.markup() }
            ToolToggle(symbol: "info.circle", on: image.inspectorVisible, help: "Info  I") { image.inspectorVisible.toggle() }
            PillDivider()
            IconButton(symbol: "square.and.arrow.up", size: 13, help: "Share") { image.share() }
            HStack(spacing: 0) {
                IconButton(symbol: "square.and.arrow.down", size: 13, help: "Download") { image.save() }
                ImageDropdownButton(image: image, kind: .save) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 14, height: 28)
                }
                .help("Download as…")
            }
            ImageDropdownButton(image: image, kind: .more) {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .help("More")
        }
        .padding(.horizontal, 6)
        .frame(height: 42)
        .background(Capsule().fill(palette.menu))
        .overlay(Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .modifier(CardShadow(cornerRadius: 21, opacity: 0.3, radius: 14, y: 5))
        .fixedSize()
    }

    /// The file's name over "4032 × 3024 · JPEG · 2.4 MB".
    private struct Identity: View {
        let image: ImageViewer

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: image.isAnimated ? "photo.stack" : "photo")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Text(image.filename)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let info = image.info {
                        Text([info.dimensions, info.formatName, info.fileSizeText].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: 200, alignment: .leading)
            }
            .help(image.filename)
        }
    }
}

private struct PillDivider: View {
    var body: some View {
        Rectangle()
            .fill(.primary.opacity(0.12))
            .frame(width: 1, height: 18)
            .padding(.horizontal, 4)
    }
}

/// An icon button that stays lit while its tool or panel is on.
private struct ToolToggle: View {
    @Environment(\.accent) private var accent
    let symbol: String
    let on: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(on ? AnyShapeStyle(accent) : AnyShapeStyle(.primary.opacity(hovering ? 0.95 : 0.62)))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(on ? AnyShapeStyle(accent.opacity(0.18)) : AnyShapeStyle(.primary.opacity(hovering ? 0.1 : 0)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(help)
        .accessibilityLabel(Text(IconButton.accessibleName(help: help, symbol: symbol)))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Dropdowns

struct ImageDropdownAnchorKey: PreferenceKey {
    static var defaultValue: [ImageViewer.Dropdown: Anchor<CGRect>] = [:]
    static func reduce(value: inout [ImageViewer.Dropdown: Anchor<CGRect>], nextValue: () -> [ImageViewer.Dropdown: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct ImageDropdownButton<Label: View>: View {
    let image: ImageViewer
    let kind: ImageViewer.Dropdown
    @ViewBuilder let label: () -> Label
    @State private var hovering = false

    var body: some View {
        let open = image.dropdown == kind
        Button {
            image.dropdown = open ? nil : kind
        } label: {
            label()
                .foregroundStyle(.primary.opacity(open || hovering ? 0.95 : 0.65))
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.primary.opacity(open ? 0.12 : (hovering ? 0.08 : 0)))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .anchorPreference(key: ImageDropdownAnchorKey.self, value: .bounds) { [kind: $0] }
    }
}

private struct ImageDropdownLayer: View {
    let image: ImageViewer
    let anchors: [ImageViewer.Dropdown: Anchor<CGRect>]
    let palette: PDFPalette

    var body: some View {
        GeometryReader { geo in
            if let open = image.dropdown, let anchor = anchors[open] {
                let button = geo[anchor]
                let width: CGFloat = open == .zoom ? 196 : 260
                let x = open == .zoom
                    ? max(8, min(button.midX - width / 2, geo.size.width - width - 8))
                    : min(button.maxX - width, geo.size.width - width - 8)
                let top = button.maxY + 8
                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.001)
                        .onTapGesture { image.dropdown = nil }
                    menu(open, maxHeight: geo.size.height - top - 10)
                        .frame(width: width)
                        .offset(x: max(8, x), y: top)
                        .transition(.scale(scale: 0.96, anchor: .top).combined(with: .opacity))
                        .id(open)
                }
                .onExitCommand { image.dropdown = nil }
            }
        }
    }

    @ViewBuilder
    private func menu(_ kind: ImageViewer.Dropdown, maxHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let content = Group {
            switch kind {
            case .zoom: ImageZoomMenu(image: image)
            case .save: ImageSaveMenu(image: image)
            case .more: ImageMoreMenu(image: image)
            }
        }
        .padding(5)
        ViewThatFits(in: .vertical) {
            card(content, shape: shape)
            card(ScrollView(.vertical) { content }.scrollIndicators(.never).frame(height: max(120, maxHeight)), shape: shape)
        }
        .frame(height: max(120, maxHeight), alignment: .top)
    }

    private func card(_ content: some View, shape: RoundedRectangle) -> some View {
        content
            .background(shape.fill(palette.menu))
            .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
            .clipShape(shape)
            .modifier(CardShadow(cornerRadius: 12, opacity: 0.32, radius: 16, y: 6))
    }
}

/// Runs a menu's action once it has closed, so a card or panel opening isn't fighting its
/// animation.
private func run(_ image: ImageViewer, _ action: @escaping () -> Void) {
    image.dropdown = nil
    DispatchQueue.main.async(execute: action)
}

private struct ImageZoomMenu: View {
    let image: ImageViewer

    var body: some View {
        let custom = image.zoomMode == .custom
        VStack(spacing: 1) {
            MenuRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Fit", shortcut: "0", checked: image.zoomMode == .fit) { set(.fit) }
            MenuRow(symbol: "rectangle.expand.vertical", title: "Fill", checked: image.zoomMode == .fill) { set(.fill) }
            MenuRow(symbol: "1.magnifyingglass", title: "Actual Size", shortcut: "1", checked: custom && abs(image.scale - 1) < 0.005) {
                set(.custom, 1)
            }
            MenuDivider()
            ForEach([0.25, 0.5, 2, 4, 8] as [CGFloat], id: \.self) { level in
                MenuRow(symbol: nil, title: "\(Int(level * 100))%", checked: custom && abs(image.scale - level) < 0.005) {
                    set(.custom, level)
                }
            }
        }
    }

    private func set(_ mode: ImageViewer.ZoomMode, _ scale: CGFloat? = nil) {
        image.dropdown = nil
        image.setZoom(mode, scale: scale)
    }
}

private struct ImageSaveMenu: View {
    let image: ImageViewer

    var body: some View {
        let current = image.info?.typeIdentifier.flatMap(ImageFormat.init(typeIdentifier:))
        VStack(spacing: 1) {
            MenuRow(symbol: "square.and.arrow.down", title: "Download \(image.info?.formatName ?? "Image")") { run(image) { image.save() } }
            MenuDivider()
            ForEach(ImageFormat.allCases.filter { $0 != current }, id: \.self) { format in
                MenuRow(symbol: nil, title: "Download as \(format.title)") { run(image) { image.save(as: format) } }
            }
            if image.isAnimated {
                MenuDivider()
                MenuRow(symbol: "photo", title: "Download Frame \(image.frameIndex + 1) as PNG") { run(image) { image.saveFrame() } }
            } else if !image.orientation.isIdentity {
                MenuDivider()
                MenuRow(symbol: "rotate.right", title: "Download as Shown (PNG)") { run(image) { image.saveFrame() } }
            }
        }
    }
}

private struct ImageMoreMenu: View {
    let image: ImageViewer

    var body: some View {
        VStack(spacing: 1) {
            MenuRow(symbol: "doc.on.doc", title: "Copy Image", shortcut: "⌘C") { run(image) { image.copyImage() } }
            MenuRow(symbol: "link", title: "Copy Image Address") { run(image) { image.copyAddress() } }
            MenuRow(symbol: "magnifyingglass", title: "Search with Google Lens", disabled: !image.canSearchByImage) {
                run(image) { image.searchWithGoogleLens() }
            }
            MenuDivider()
            MenuRow(symbol: "arrow.up.forward.app", title: "Open in \(image.appName ?? "Preview")") { run(image) { image.openInApp() } }
            if image.url?.isFileURL == true {
                MenuRow(symbol: "folder", title: "Show in Finder") { run(image) { image.showInFinder() } }
            }
            MenuDivider()
            SegmentRow(
                title: "Flip",
                options: [
                    .init(id: "h", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", help: "Flip Horizontally  F"),
                    .init(id: "v", symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down", help: "Flip Vertically  ⇧F"),
                ],
                selected: nil
            ) { image.flip(horizontal: $0 == "h") }
            if !image.orientation.isIdentity {
                MenuRow(symbol: "arrow.counterclockwise", title: "Reset Rotation") { run(image) { image.resetOrientation() } }
            }
            if image.info?.hasAlpha == true {
                MenuRow(symbol: "checkerboard.rectangle", title: "Transparency Grid", shortcut: "G", checked: image.transparencyGrid) {
                    image.transparencyGrid.toggle()
                }
            }
        }
    }
}

// MARK: - Bottom bits

private struct FloatingPill<Content: View>: View {
    let palette: PDFPalette
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Capsule().fill(palette.menu))
            .overlay(Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
            .modifier(CardShadow(cornerRadius: 18, opacity: 0.28, radius: 12, y: 4))
    }
}

/// The colour under the pointer while picking.
private struct PickerReadout: View {
    let image: ImageViewer
    let palette: PDFPalette

    var body: some View {
        FloatingPill(palette: palette) {
            HStack(spacing: 9) {
                if let sample = image.sample {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(nsColor: sample.color))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.primary.opacity(0.25), lineWidth: 0.5))
                        .frame(width: 20, height: 20)
                    Text(sample.hex)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    Text(sample.rgb)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if sample.alpha < 0.999 {
                        Text("\(Int((sample.alpha * 100).rounded()))% opaque")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Text("x \(sample.x)  y \(sample.y)")
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text("Click to copy")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                } else {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Point at the picture to read a colour; click to copy it")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
    }
}

private struct LiveTextStatus: View {
    let state: ImageViewer.LiveTextState
    let palette: PDFPalette

    var body: some View {
        if let text {
            FloatingPill(palette: palette) {
                HStack(spacing: 8) {
                    if state == .analyzing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "text.viewfinder")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(text)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize()
        }
    }

    private var text: String? {
        switch state {
        case .analyzing: "Looking for text…"
        case .ready: "Select text, or click a highlighted item"
        case .nothingFound: "No text found in this picture"
        case .failed: "Live Text couldn’t read this picture"
        case .off: nil
        }
    }
}

/// The minimap while the picture is zoomed past fitting. Its own view, so the viewport changing
/// on every scroll step only redraws this.
private struct MinimapSlot: View {
    let image: ImageViewer
    let palette: PDFPalette

    var body: some View {
        if image.viewport != nil, let preview = image.preview {
            Minimap(image: image, preview: preview, palette: palette)
                .transition(.opacity)
        }
    }
}

/// Where the view is in a zoomed-in picture. Click or drag to move it.
private struct Minimap: View {
    let image: ImageViewer
    let preview: NSImage
    let palette: PDFPalette

    var body: some View {
        let size = image.orientedSize
        let side: CGFloat = 132
        let scale = side / max(size.width, size.height, 1)
        let frame = CGSize(width: max(24, size.width * scale), height: max(24, size.height * scale))
        ZStack(alignment: .topLeading) {
            Image(nsImage: preview)
                .resizable()
                .interpolation(.medium)
                .rotationEffect(.degrees(Double(image.orientation.quarterTurns) * 90))
                .scaleEffect(x: image.orientation.flippedHorizontally ? -1 : 1, y: image.orientation.flippedVertically ? -1 : 1)
                .frame(width: image.orientation.quarterTurns % 2 == 1 ? frame.height : frame.width,
                       height: image.orientation.quarterTurns % 2 == 1 ? frame.width : frame.height)
                .frame(width: frame.width, height: frame.height)
                .opacity(0.85)
            if let viewport = image.viewport {
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 1.5)
                    .background(Rectangle().fill(Color.white.opacity(0.12)))
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .frame(width: max(6, viewport.width * frame.width), height: max(6, viewport.height * frame.height))
                    .offset(x: viewport.minX * frame.width, y: viewport.minY * frame.height)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { value in
                image.pan(toNormalized: CGPoint(x: value.location.x / frame.width, y: value.location.y / frame.height))
            }
        )
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.menu))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .modifier(CardShadow(cornerRadius: 10, opacity: 0.28, radius: 10, y: 3))
        .help("Drag to move around the picture")
    }
}

/// Play / pause, the frame, a scrubber and the speed, for an animation.
private struct PlaybackBar: View {
    let image: ImageViewer
    let palette: PDFPalette

    var body: some View {
        FloatingPill(palette: palette) {
            HStack(spacing: 6) {
                IconButton(symbol: "backward.frame.fill", size: 11, side: 26, help: "Previous Frame  ,") { image.step(forward: false) }
                IconButton(symbol: image.playing ? "pause.fill" : "play.fill", size: 13, side: 26,
                           help: image.playing ? "Pause  Space" : "Play  Space") { image.togglePlayback() }
                IconButton(symbol: "forward.frame.fill", size: 11, side: 26, help: "Next Frame  .") { image.step(forward: true) }
                Slider(
                    value: Binding(
                        get: { Double(image.frameIndex) },
                        set: { image.seek(to: Int($0.rounded())) }
                    ),
                    in: 0...Double(max(1, image.frameCount - 1))
                )
                .controlSize(.small)
                .frame(width: 180)
                Text("\(image.frameIndex + 1) / \(image.frameCount)")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 58)
                Button { image.cycleSpeed() } label: {
                    Text(Self.speedLabel(image.speed))
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .frame(width: 38, height: 22)
                        .background(Capsule().fill(.primary.opacity(0.08)))
                }
                .buttonStyle(SquishButtonStyle())
                .help("Playback Speed")
            }
        }
        .fixedSize()
        .onHover { image.chromeHeld = $0 }
    }

    static func speedLabel(_ speed: Double) -> String {
        speed == speed.rounded() ? "\(Int(speed))×" : String(format: "%g×", speed)
    }
}

// MARK: - Inspector

/// What the file says about itself: the file, the picture, the camera, where it was taken, and
/// its main colours.
private struct ImageInspector: View {
    let image: ImageViewer
    let info: ImageInfo
    let palette: PDFPalette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            HStack {
                Text("Info")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                IconButton(symbol: "xmark", size: 10, weight: .bold, side: 22, help: "Hide Info  I") { image.inspectorVisible = false }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)
            Rectangle().fill(.primary.opacity(0.1)).frame(height: 0.5)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 16) {
                    section("File") {
                        row("Name", image.filename)
                        if let url = image.url {
                            row(url.isFileURL ? "Where" : "Address", url.isFileURL ? url.deletingLastPathComponent().path : url.absoluteString, lines: 3)
                        }
                        row("Size", info.fileSizeText)
                        row("Format", info.formatName)
                    }
                    section("Picture") {
                        row("Dimensions", info.dimensions + " px")
                        row("Megapixels", info.megapixels)
                        row("Aspect ratio", info.aspectRatio)
                        row("Colour", info.colorDescription)
                        row("Depth", info.bitDepth.map { "\($0)-bit" })
                        row("Transparency", info.hasAlpha ? "Yes" : "No")
                        row("Resolution", info.dpi.map { "\(Int($0.rounded())) dpi" })
                        if image.isAnimated {
                            row("Frames", "\(info.frameCount)")
                            row("Length", info.duration.map { String(format: "%.2f s", $0) })
                        }
                        if image.reduced {
                            Text("Shown scaled down: at full size it would need more memory than a tab should use.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if info.hasCameraDetails || info.software != nil {
                        section("Camera") {
                            row("Camera", info.camera)
                            row("Lens", info.lens)
                            row("Exposure", info.exposure)
                            row("Focal length", info.focal)
                            row("Taken", info.dateTaken.map { $0.formatted(date: .abbreviated, time: .shortened) })
                            row("Software", info.software)
                        }
                    }
                    if info.hasLocation {
                        section("Location") {
                            row("Coordinates", info.coordinates)
                            row("Altitude", info.altitude.map { String(format: "%.0f m", $0) })
                            Button {
                                if let lat = info.latitude, let lon = info.longitude,
                                   let url = URL(string: "https://maps.apple.com/?ll=\(lat),\(lon)&q=\(image.filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Photo")") {
                                    NSWorkspace.shared.open(url)
                                }
                            } label: {
                                Label("Open in Maps", systemImage: "map")
                                    .font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .frame(height: 24)
                                    .background(Capsule().fill(.primary.opacity(0.08)))
                            }
                            .buttonStyle(SquishButtonStyle(scale: 0.96))
                            .help("Opens Maps at this spot. Nothing is sent until you click.")
                        }
                    }
                    if let colors = image.appearance?.keyColors, !colors.isEmpty {
                        section("Colours") {
                            ColorRows(image: image, colors: colors)
                        }
                    }
                }
                .padding(14)
            }
            .scrollIndicators(.never)
        }
        .background(shape.fill(palette.menu))
        .overlay(shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .clipShape(shape)
        .modifier(CardShadow(cornerRadius: 14, opacity: 0.3, radius: 14, y: 5))
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String?, lines: Int = 2) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 84, alignment: .leading)
                Text(value)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(lines)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// The main colours: a bar of their shares, then each with its hex. Click one to copy it.
private struct ColorRows: View {
    let image: ImageViewer
    let colors: [KeyColor]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 1) {
                    ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                        Rectangle()
                            .fill(Color(nsColor: color.nsColor))
                            .frame(width: max(3, (geo.size.width - CGFloat(colors.count - 1)) * color.share / max(0.01, colors.reduce(0) { $0 + $1.share })))
                    }
                }
            }
            .frame(height: 14)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.primary.opacity(0.18), lineWidth: 0.5))

            ForEach(Array(colors.enumerated()), id: \.offset) { _, color in
                ColorRow(color: color) { image.copyText(color.hex, toast: "Copied \(color.hex)", symbol: "paintpalette") }
            }
        }
    }

    private struct ColorRow: View {
        let color: KeyColor
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(nsColor: color.nsColor))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.primary.opacity(0.2), lineWidth: 0.5))
                        .frame(width: 16, height: 16)
                    Text(color.hex)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    Spacer()
                    Text("\(Int((color.share * 100).rounded()))%")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .opacity(hovering ? 1 : 0)
                }
                .padding(.horizontal, 6)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.primary.opacity(hovering ? 0.08 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Copy \(color.hex)")
        }
    }
}
