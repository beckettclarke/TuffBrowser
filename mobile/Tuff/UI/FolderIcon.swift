import SwiftUI

/// A folder's icon, as the desktop app draws it (`FolderIcon` there): its back cover and front flap pivot apart
/// around the bottom hinge as it opens. An SF Symbol of its own is on the flap, and moves with it.
struct FolderIcon: View {
    let isOpen: Bool
    var size: CGFloat = 18
    var tint: Color?
    var icon: String?

    var body: some View {
        AnimatedFolderGlyph(openProgress: isOpen ? 1 : 0, size: size, tint: tint, icon: icon)
            .frame(width: size, height: size)
            .animation(.spring(response: 0.28, dampingFraction: 0.76), value: isOpen)
            .accessibilityHidden(true)
    }
}

extension FolderLook.Tint {
    var color: Color { Color(red: red, green: green, blue: blue) }

    /// Menus draw symbols in one colour unless they come as pictures.
    func picture(_ symbol: String = "circle.fill") -> Image {
        let image = UIImage(systemName: symbol)?.withTintColor(UIColor(color), renderingMode: .alwaysOriginal)
        return image.map(Image.init(uiImage:)) ?? Image(systemName: symbol)
    }
}

extension SavedFolder {
    var tint: FolderLook.Tint? { FolderLook.tints.first { $0.name == color?.lowercased() } }
}

/// Every icon a folder can have, the plain folder first.
struct FolderIconPicker: View {
    @Environment(Browser.self) private var browser
    let folder: SavedFolder

    private static let cell: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Folder Icon").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if folder.icon != nil {
                    Button("Reset") { pick(nil) }.font(.system(size: 13, weight: .medium))
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell), spacing: 6), count: 6), spacing: 6) {
                cell(nil) { FolderIcon(isOpen: false, size: 20, tint: folder.tint?.color) }
                ForEach(FolderLook.icons, id: \.self) { symbol in
                    cell(symbol) {
                        Image(systemName: symbol)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(folder.tint.map { AnyShapeStyle($0.color) } ?? AnyShapeStyle(.primary))
                    }
                }
            }
        }
        .foregroundStyle(.primary)
        .padding(16)
        .fixedSize()
        .presentationCompactAdaptation(.popover)
    }

    private func cell(_ symbol: String?, @ViewBuilder content: () -> some View) -> some View {
        let selected = folder.icon == symbol, shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return Button { pick(symbol) } label: {
            content()
                .frame(width: Self.cell, height: Self.cell)
                .background(Color.primary.opacity(selected ? 0.16 : 0.05), in: shape)
                .overlay { shape.strokeBorder(Color.primary.opacity(selected ? 0.25 : 0)) }
                .contentShape(shape)
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(symbol?.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " ") ?? "Plain folder")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func pick(_ symbol: String?) {
        Haptics.select()
        withAnimation(.snappy(duration: 0.25)) { browser.updateFolder(folder.id) { $0.icon = symbol } }
    }
}

private struct AnimatedFolderGlyph: View, Animatable {
    @Environment(\.colorScheme) private var colorScheme
    var openProgress: CGFloat
    let size: CGFloat
    let tint: Color?
    let icon: String?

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
            // When a custom symbol sits inside the front flap, deepen the backing slightly so
            // the glyph reads clearly at small sizes.
            let hasIcon = icon != nil
            let backFillOpacity = (colorScheme == .dark ? 0.24 : 0.18) + 0.04 * tClamped
            let frontFillColor: Color = if let tint {
                tint.opacity(colorScheme == .dark ? (hasIcon ? 0.14 : 0.34) : (hasIcon ? 0.12 : 0.26))
            } else {
                colorScheme == .dark ? Color.black.opacity(hasIcon ? 0.78 : 0.55) : Color.white.opacity(hasIcon ? 0.85 : 0.65)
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

                // 3. Front flap (cover fill + optional badge icon + outline).
                layer.blendMode = .normal
                if hasIcon, tint != nil {
                    let backing = colorScheme == .dark ? Color.black.opacity(0.65) : Color.white.opacity(0.78)
                    layer.fill(frontPath, with: .color(backing))
                }
                layer.fill(frontPath, with: .color(frontFillColor))
                if hasIcon, let resolved = layer.resolveSymbol(id: "icon") {
                    layer.drawLayer { badge in
                        badge.clip(to: frontPath)
                        let flapCenter = CGPoint(x: 0, y: -0.375).applying(frontTransform)
                        badge.translateBy(x: flapCenter.x, y: flapCenter.y)
                        badge.concatenate(CGAffineTransform(
                            a: scaleX, b: 0,
                            c: -0.35 * t * frontScaleY, d: frontScaleY,
                            tx: 0, ty: 0
                        ))
                        badge.draw(resolved, at: .zero, anchor: .center)
                    }
                }
                layer.stroke(frontPath, with: strokeShading, style: stroke)
            }
        } symbols: {
            if let icon {
                let symbol = Image(systemName: icon)
                    .resizable()
                    .scaledToFit()
                    .font(.system(size: max(8, size * 0.58), weight: .bold))
                    .frame(width: size * 0.60, height: size * 0.46)
                Group {
                    if let tint {
                        symbol.foregroundStyle(tint)
                    } else {
                        symbol
                    }
                }
                .tag("icon")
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
