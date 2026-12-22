import SwiftUI

/// A two-layer folder icon whose back cover and front flap pivot apart around the bottom hinge as
/// it opens, and close back flush when collapsed. Uses an isolated `Canvas` layer with
/// `.destinationOut` occlusion so the back plate never bleeds through the front flap, while
/// adapting to light, dark, and tinted space surfaces.
///
/// When `icon` is set to an SF Symbol name, renders that symbol instead (tinted with `tint` if
/// provided, or inheriting the surrounding foreground style).
struct FolderIcon: View {
    let isOpen: Bool
    var size: CGFloat = 16
    var tint: Color? = nil
    var icon: String? = nil

    var body: some View {
        Group {
            if let icon {
                let symbol = Image(systemName: icon)
                    .font(.system(size: size * 0.84, weight: .semibold))
                if let tint {
                    symbol.foregroundStyle(tint)
                } else {
                    symbol
                }
            } else {
                AnimatedFolderGlyph(openProgress: isOpen ? 1 : 0, size: size, tint: tint)
                    .animation(AppSettings.shared.animationsEnabled ? Self.spring : nil, value: isOpen)
            }
        }
        .frame(width: size, height: size)
    }

    private static let spring = Animation.spring(response: 0.28, dampingFraction: 0.76)
}

/// Popover grid for choosing a folder's custom SF Symbol icon or resetting back to the default
/// animated folder glyph.
struct FolderIconPicker: View {
    @Environment(BrowserState.self) private var state
    let folder: Folder

    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 6), count: 6)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Folder Icon")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if folder.icon != nil {
                    Button("Reset") {
                        withAnimation(Motion.snappy) { state.setIcon(nil, for: folder) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: columns, spacing: 6) {
                Button {
                    withAnimation(Motion.snappy) { state.setIcon(nil, for: folder) }
                } label: {
                    FolderIcon(isOpen: false, size: 15, tint: folder.tintColor)
                        .frame(width: 30, height: 30)
                        .background(tileBackground(selected: folder.icon == nil))
                        .contentShape(Rectangle())
                }
                .buttonStyle(SquishButtonStyle())
                .help("Default Folder")

                ForEach(Folder.icons, id: \.self) { symbol in
                    Button {
                        withAnimation(Motion.snappy) { state.setIcon(symbol, for: folder) }
                    } label: {
                        let glyph = Image(systemName: symbol)
                            .font(.system(size: 13, weight: .medium))
                        Group {
                            if let tint = folder.tintColor {
                                glyph.foregroundStyle(tint)
                            } else {
                                glyph
                            }
                        }
                        .frame(width: 30, height: 30)
                        .background(tileBackground(selected: folder.icon == symbol))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SquishButtonStyle())
                }
            }
        }
        .padding(14)
    }

    private func tileBackground(selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.primary.opacity(selected ? 0.16 : 0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.primary.opacity(selected ? 0.25 : 0), lineWidth: 1)
            )
    }
}

private struct AnimatedFolderGlyph: View, Animatable {
    @Environment(\.colorScheme) private var colorScheme
    var openProgress: CGFloat
    let size: CGFloat
    let tint: Color?

    var animatableData: CGFloat {
        get { openProgress }
        set { openProgress = newValue }
    }

    var body: some View {
        // Draw into a slightly larger unclipped canvas centered inside the fixed `size × size`
        // layout frame so the tilted open covers never clip or shift adjacent labels.
        Canvas { context, canvasSize in
            let t = max(0, openProgress)
            let tClamped = min(1, t)

            let cx = canvasSize.width / 2
            let cy = canvasSize.height / 2
            let w = size * 0.87
            let h = size * 0.85
            let lineWidth = max(1.2, size * 0.095)
            let stroke = StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)

            // Keep the bottom hinge grounded while subtly balancing the vertical center as the
            // open covers foreshorten.
            let bottomY = cy + h * (0.50 - 0.04 * t)
            let scaleX = 1 - 0.22 * t
            let backScaleY = 1 - 0.13 * t
            let frontScaleY = 1 - 0.21 * t

            // Normalized coordinates: x in [-0.5, +0.5], y in [-1, 0] with y = 0 at the bottom hinge.
            // Positive `c` shifts negative y (the top) to the left; negative `c` shifts it right.
            let backTransform = CGAffineTransform(
                a: w * scaleX, b: 0,
                c: (0.27 * t) * (h * backScaleY), d: h * backScaleY,
                tx: cx, ty: bottomY
            )
            let frontTransform = CGAffineTransform(
                a: w * scaleX, b: 0,
                c: (-0.35 * t) * (h * frontScaleY), d: h * frontScaleY,
                tx: cx, ty: bottomY
            )

            let backPath = Self.backUnitPath.applying(backTransform)
            let frontPath = Self.frontUnitPath.applying(frontTransform)

            // Subtle depth shading: translucent tint inside the back folder, and a contrasting
            // cover tint inside the front flap (deeper in dark mode, brighter in light mode).
            let backFillOpacity = (colorScheme == .dark ? 0.24 : 0.18) + 0.04 * tClamped
            let frontFillColor: Color = if let tint {
                tint.opacity(colorScheme == .dark ? 0.34 : 0.26)
            } else {
                colorScheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.65)
            }
            let strokeShading: GraphicsContext.Shading = tint.map { .color($0) } ?? .foreground

            // Composite in an isolated transparency layer so `.destinationOut` only erases the
            // back plate behind the front flap and never punches through the window backdrop.
            context.drawLayer { layer in
                // 1. Back cover (interior fill + outline).
                layer.drawLayer { back in
                    back.opacity = tint != nil ? min(0.55, backFillOpacity + 0.16) : backFillOpacity
                    back.fill(backPath, with: strokeShading)
                }
                layer.stroke(backPath, with: strokeShading, style: stroke)

                // 2. Occlude the back cover wherever the front flap sits in front of it,
                //    including its stroke so translucent foreground colors never double-stack.
                layer.blendMode = .destinationOut
                layer.fill(frontPath, with: .color(.black))
                layer.stroke(frontPath, with: .color(.black), style: stroke)

                // 3. Front flap (cover fill + outline).
                layer.blendMode = .normal
                layer.fill(frontPath, with: .color(frontFillColor))
                layer.stroke(frontPath, with: strokeShading, style: stroke)
            }
        }
        .frame(width: size * 1.45, height: size * 1.25)
    }

    /// Back folder silhouette in unit coordinates: x in [-0.5, 0.5], y in [-1, 0].
    private static let backUnitPath: Path = {
        let l: CGFloat = -0.5
        let r: CGFloat = 0.5
        let top: CGFloat = -1.0
        let shelf: CGFloat = -0.84
        let bot: CGFloat = 0.0
        let cr: CGFloat = 0.18
        let tr: CGFloat = 0.16

        var p = Path()
        p.move(to: CGPoint(x: l, y: top + tr))
        p.addQuadCurve(to: CGPoint(x: l + tr, y: top), control: CGPoint(x: l, y: top))
        // Tab top, then smooth shoulder down to the right shelf.
        p.addLine(to: CGPoint(x: -0.14, y: top))
        p.addCurve(
            to: CGPoint(x: 0.04, y: shelf),
            control1: CGPoint(x: -0.05, y: top),
            control2: CGPoint(x: -0.04, y: shelf)
        )
        p.addLine(to: CGPoint(x: r - tr, y: shelf))
        p.addQuadCurve(to: CGPoint(x: r, y: shelf + tr), control: CGPoint(x: r, y: shelf))
        p.addLine(to: CGPoint(x: r, y: bot - cr))
        p.addQuadCurve(to: CGPoint(x: r - cr, y: bot), control: CGPoint(x: r, y: bot))
        p.addLine(to: CGPoint(x: l + cr, y: bot))
        p.addQuadCurve(to: CGPoint(x: l, y: bot - cr), control: CGPoint(x: l, y: bot))
        p.closeSubpath()
        return p
    }()

    /// Front flap rounded rectangle in unit coordinates: x in [-0.5, 0.5], y in [-0.75, 0].
    private static let frontUnitPath: Path = {
        let l: CGFloat = -0.5
        let r: CGFloat = 0.5
        let top: CGFloat = -0.75
        let bot: CGFloat = 0.0
        let crTop: CGFloat = 0.17
        let crBot: CGFloat = 0.18

        var p = Path()
        p.move(to: CGPoint(x: l, y: top + crTop))
        p.addQuadCurve(to: CGPoint(x: l + crTop, y: top), control: CGPoint(x: l, y: top))
        p.addLine(to: CGPoint(x: r - crTop, y: top))
        p.addQuadCurve(to: CGPoint(x: r, y: top + crTop), control: CGPoint(x: r, y: top))
        p.addLine(to: CGPoint(x: r, y: bot - crBot))
        p.addQuadCurve(to: CGPoint(x: r - crBot, y: bot), control: CGPoint(x: r, y: bot))
        p.addLine(to: CGPoint(x: l + crBot, y: bot))
        p.addQuadCurve(to: CGPoint(x: l, y: bot - crBot), control: CGPoint(x: l, y: bot))
        p.closeSubpath()
        return p
    }()
}
