import SwiftUI

/// Settings → Appearance: how Tuff looks, each choice drawn in miniature, in the space's own colour.
struct AppearanceSettings: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(Appearance.allCases) { choice in
                        PictureChoice(title: choice.title, selected: settings.appearance == choice, radius: 13) {
                            settings.appearance = choice
                        } picture: {
                            appearance(choice).frame(height: 128)
                        }
                        .frame(maxWidth: 84)
                    }
                }
                .choiceRow()
                Toggle("True Black", isOn: $settings.trueBlack)
            } header: { Text("Theme") } footer: {
                Text("True Black makes solid bars in the dark theme, and what’s around your tabs, pure black.")
            }
            Section("Accent Colour") { AccentPicker(settings: settings) }
            Section {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(BarStyle.allCases) { style in
                        PictureChoice(title: style.title, selected: settings.barStyle == style, radius: 16) {
                            settings.barStyle = style
                        } picture: {
                            MiniPhone(space: browser.space, bar: style, tint: settings.tintStrength, header: Mini.header).frame(height: 172)
                        }
                        .frame(maxWidth: 112)
                    }
                }
                .choiceRow()
                // A seamless bar is the page's colour.
                if settings.barStyle != .seamless || UIDevice.current.userInterfaceIdiom == .pad {
                    LabeledContent("Space’s Colour") {
                        Slider(value: $settings.tintStrength, in: 0...3, step: 0.25) { Text("Space’s Colour") } minimumValueLabel: {
                            Image(systemName: "drop").foregroundStyle(.secondary)
                        } maximumValueLabel: { Image(systemName: "drop.fill").foregroundStyle(.secondary) }
                            .frame(maxWidth: 220)
                            .accessibilityValue(settings.tintStrength.formatted(.percent))
                    }
                }
            } header: { Text("Bars") } footer: { Text(settings.barStyle.summary) }
            // Where a window can be wide enough.
            if UIDevice.current.userInterfaceIdiom == .pad {
                Section("Tabs") {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(TabLayout.allCases) { layout in
                            PictureChoice(title: layout.title, selected: settings.tabLayout == layout, radius: 13) {
                                settings.tabLayout = layout
                            } picture: {
                                MiniWindow(space: browser.space, tint: settings.tintStrength, onRight: settings.sidebarOnRight, layout: layout, bookmarks: settings.showsBookmarksBar).frame(height: 116)
                            }
                            .frame(maxWidth: 168)
                        }
                    }
                    .choiceRow()
                    if settings.tabLayout == .horizontal { Toggle("Bookmarks Bar", isOn: $settings.showsBookmarksBar) }
                    if settings.tabLayout == .sidebar { Toggle("Sidebar on the Right", isOn: $settings.sidebarOnRight) }
                }
            }
            Section {
                loading
                if settings.loadingBackdrop == .color {
                    ColorPicker("Colour", selection: Binding {
                        Color(PageColor.color(hex: settings.loadingColor) ?? .black)
                    } set: { settings.loadingColor = "#" + PageColor.hex(UIColor($0)) }, supportsOpacity: false)
                }
            } header: { Text("While Pages Load") } footer: { Text("What a page’s place shows until the page appears.") }
            Section {
                NavigationLink("Toolbar", value: SettingsPage.toolbar)
                NavigationLink("Page Menu", value: SettingsPage.pageMenu)
                NavigationLink("Start Screen", value: SettingsPage.startScreen)
                NavigationLink(value: SettingsPage.appIcon) {
                    HStack {
                        Text("App Icon")
                        Spacer()
                        AppIconPicture(icon: .current).frame(width: 30, height: 30).clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
            }
            // An iPad has none.
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    Picker("Haptics", selection: $settings.haptics) {
                        ForEach(HapticLevel.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Text("Fewer leaves out the taps for buttons, and keeps those that say something was done, closed or can’t be.")
                }
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func appearance(_ choice: Appearance) -> some View {
        let phone = MiniPhone(space: browser.space, bar: settings.barStyle, tint: settings.tintStrength)
        switch choice {
        case .light: phone.environment(\.colorScheme, .light)
        case .dark: phone.environment(\.colorScheme, .dark)
        case .system:
            phone.environment(\.colorScheme, .light)
                .overlay {
                    phone.environment(\.colorScheme, .dark).mask {
                        HStack(spacing: 0) {
                            Color.clear
                            Color.black
                        }
                    }
                }
        case .matchSpace:
            let style = browser.space.interfaceStyle
            phone.environment(\.colorScheme, style == .unspecified ? scheme : style == .dark ? .dark : .light)
                .overlay {
                    Image(systemName: browser.space.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(Color(browser.space.tint), in: Circle())
                }
        }
    }

    private var loading: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(LoadingBackdrop.allCases) { backdrop in
                        PictureChoice(title: backdrop.title, selected: settings.loadingBackdrop == backdrop, radius: 14) {
                            settings.loadingBackdrop = backdrop
                        } picture: {
                            LoadingBackdropView(backdrop: backdrop, logoWidth: 44, preview: true).frame(height: 128)
                        }
                        .frame(width: 92)
                        .id(backdrop)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollIndicators(.hidden)
            .onAppear { scroller.scrollTo(settings.loadingBackdrop, anchor: .center) }
        }
        .listRowInsets(EdgeInsets())
    }
}

/// The accent colours: the system's, the space's, a few more, and any other.
private struct AccentPicker: View {
    @Environment(Browser.self) private var browser
    @Bindable var settings: AppSettings

    private var custom: Bool { settings.accent.hasPrefix("#") && !Accent.presets.contains(settings.accent) }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 10)], spacing: 12) {
            swatch(Accent.standard, Color(.systemBlue), name: "Blue")
            swatch(Accent.space, Color(browser.space.tint), name: "Space’s Colour", symbol: browser.space.icon)
            ForEach(Array(zip(Accent.presets, ["Red", "Orange", "Yellow", "Green", "Teal", "Purple", "Pink", "Grey"])), id: \.0) { hex, name in
                swatch(hex, Color(PageColor.color(hex: hex) ?? .gray), name: name)
            }
            ColorPicker("Another Colour", selection: Binding {
                Color(browser.accent ?? .systemBlue)
            } set: { settings.accent = "#" + PageColor.hex(UIColor($0)) }, supportsOpacity: false)
                .labelsHidden()
                .frame(width: 40, height: 40)
                .overlay { ring(custom) }
        }
        .padding(.vertical, 6)
    }

    private func swatch(_ value: String, _ colour: Color, name: String, symbol: String? = nil) -> some View {
        let selected = settings.accent == value
        return Button {
            Haptics.select()
            settings.accent = value
        } label: {
            Circle().fill(colour)
                .overlay {
                    if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(.white) }
                }
                .frame(width: 30, height: 30)
                .frame(width: 40, height: 40)
                .overlay { ring(selected) }
                .contentShape(Circle())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func ring(_ shown: Bool) -> some View {
        Circle().strokeBorder(.primary.opacity(0.7), lineWidth: 2).opacity(shown ? 1 : 0).allowsHitTesting(false)
    }
}

private extension View {
    /// A row of pictures to choose from.
    func choiceRow() -> some View {
        frame(maxWidth: .infinity)
            .listRowInsets(EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14))
    }
}

private extension LoadingBackdrop {
    /// What `clear` lets through on a phone is the space's colour.
    var title: String { self == .clear ? "Space’s Colour" : label }
}

/// A choice as a picture of it, with its name under it.
struct PictureChoice<Picture: View>: View {
    let title: String
    let selected: Bool
    let radius: CGFloat
    let choose: () -> Void
    @ViewBuilder let picture: Picture

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Button {
            Haptics.select()
            choose()
        } label: {
            VStack(spacing: 8) {
                picture
                    .frame(maxWidth: .infinity)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(.primary.opacity(0.15), lineWidth: 0.75))
                    .padding(4)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius + 4, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2.5)
                            .opacity(selected ? 1 : 0)
                    }
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: selected)
        }
        .buttonStyle(PressScale(scale: 0.96))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The colours of the page in the pictures.
private enum Mini {
    static let header = Color(red: 0.93, green: 0.42, blue: 0.27)
    static let plainHeader = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.2, alpha: 1) : UIColor(white: 0.9, alpha: 1) })
    static let page = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.11, alpha: 1) : .white })
    static let photo = LinearGradient(colors: [Color(red: 0.98, green: 0.62, blue: 0.3), Color(red: 0.9, green: 0.32, blue: 0.55), Color(red: 0.36, green: 0.3, blue: 0.8)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
    static let otherPhoto = LinearGradient(colors: [Color(red: 0.2, green: 0.76, blue: 0.72), Color(red: 0.2, green: 0.45, blue: 0.9)],
                                           startPoint: .leading, endPoint: .trailing)
}

/// What the bars are made of, over whatever is behind.
private struct MiniChrome: View {
    let space: Space
    let bar: BarStyle
    let tint: Double
    let header: Color

    var body: some View {
        switch bar {
        case .glass:
            Rectangle().fill(.ultraThinMaterial)
                .overlay(LinearGradient(colors: [.clear, Color(space.tint).opacity(min(0.25 * tint, 1))], startPoint: .top, endPoint: .bottom))
        case .solid: Color(space.surface(strength: tint))
        case .seamless: header
        }
    }
}

/// Lines of text.
private struct MiniText: View {
    let widths: [CGFloat]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(widths.enumerated()), id: \.offset) { index, width in
                Capsule().fill(.primary.opacity(index == 0 ? 0.55 : 0.2)).frame(maxWidth: width).frame(height: 3.5)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Tuff on a phone, with a page under the bar.
private struct MiniPhone: View {
    let space: Space
    let bar: BarStyle
    var tint = 1.0
    /// The page's own colour at the top; nil for a page without one.
    var header: Color?

    var body: some View {
        // The picture gives the size: what's in it is cut off at the edge, not squeezed.
        Mini.page
            .overlay(alignment: .top) { page }
            .overlay(alignment: .bottom) {
                buttons
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background { MiniChrome(space: space, bar: bar, tint: tint, header: header ?? Mini.plainHeader) }
            }
            .clipped()
    }

    private var page: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Circle().frame(width: 6, height: 6)
                Capsule().frame(width: 18, height: 3)
                Spacer(minLength: 0)
            }
            .foregroundStyle(header == nil ? AnyShapeStyle(.primary.opacity(0.4)) : AnyShapeStyle(.white.opacity(0.9)))
            .padding(.horizontal, 8)
            .frame(height: 26, alignment: .bottom)
            .padding(.bottom, 6)
            .background(header ?? Mini.plainHeader)
            Group {
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Mini.photo).frame(height: 36)
                MiniText(widths: [38, 60, 48])
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Mini.otherPhoto).frame(height: 70)
            }
            .padding(.horizontal, 7)
        }
    }

    private var buttons: some View {
        let onHeader = bar == .seamless && header != nil
        return HStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 1.5).opacity(0.5).rotationEffect(.degrees(-9)).offset(x: -2)
                RoundedRectangle(cornerRadius: 1.5).rotationEffect(.degrees(9)).offset(x: 2)
            }
            .frame(width: 7, height: 10)
            Spacer(minLength: 3)
            Capsule().frame(maxWidth: 22).frame(height: 10).layoutPriority(1)
            Spacer(minLength: 3)
            Circle().frame(width: 10, height: 10)
        }
        .foregroundStyle(onHeader ? AnyShapeStyle(.white.opacity(0.75)) : AnyShapeStyle(.primary.opacity(0.4)))
        .padding(.horizontal, 9)
    }
}

/// Tuff in a wide window, with its tabs beside the page or above it.
private struct MiniWindow: View {
    let space: Space
    var tint = 1.0
    var onRight = false
    let layout: TabLayout
    let bookmarks: Bool

    var body: some View {
        Color(space.surface(strength: tint)).overlay {
            if layout == .sidebar {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Capsule().fill(.primary.opacity(0.18)).frame(height: 9)
                        ForEach(0..<4) { tab(index: $0).frame(maxWidth: .infinity) }
                        Spacer(minLength: 0)
                    }
                    .padding(7)
                    .frame(width: 48)
                    page.padding([.top, .bottom, .trailing], 5)
                }
                .environment(\.layoutDirection, onRight ? .rightToLeft : .leftToRight)
            } else {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        ForEach(0..<3) { tab(index: $0).frame(width: 30) }
                        Spacer(minLength: 0)
                    }
                    Capsule().fill(.primary.opacity(0.18)).frame(height: 8)
                    if bookmarks {
                        HStack(spacing: 5) {
                            ForEach(0..<4) { _ in Capsule().fill(.primary.opacity(0.25)).frame(width: 14, height: 3) }
                            Spacer(minLength: 0)
                        }
                    }
                    page
                }
                .padding(6)
            }
        }
        .animation(.snappy(duration: 0.24), value: bookmarks)
        .animation(.snappy(duration: 0.24), value: onRight)
    }

    private func tab(index: Int) -> some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(index == 0 ? AnyShapeStyle(Color(space.tint)) : AnyShapeStyle(.primary.opacity(0.14)))
            .frame(height: 8)
    }

    private var page: some View {
        Mini.page
            .overlay(alignment: .top) {
                VStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Mini.photo).frame(height: 32)
                    MiniText(widths: [40, 80, 62])
                }
                .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
