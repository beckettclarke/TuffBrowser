import SwiftUI

/// The icons to choose from (`mobile/AppIcons`, built by `mobile/scripts/make-app-icons.py`).
enum AppIcon: String, CaseIterable, Identifiable {
    case standard = "", light = "Light", black = "Black", blue = "Blue", teal = "Teal", purple = "Purple", pink = "Pink", orange = "Orange", green = "Green"
    case winter = "Winter", glacier = "Glacier", magma = "Magma", meadow = "Meadow", autumn = "Autumn", bubble = "Bubble", synth = "Synth", blueprint = "Blueprint", kintsugi = "Kintsugi", forged = "Forged", liquidChrome = "LiquidChrome", pixel = "Pixel", plush = "Plush"

    static let classic: [AppIcon] = [.standard, .light, .black, .blue, .teal, .purple, .pink, .orange, .green]
    static let editions: [AppIcon] = [.winter, .glacier, .magma, .meadow, .autumn, .bubble, .synth, .blueprint, .kintsugi, .forged, .liquidChrome, .pixel, .plush]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Tuff"
        case .liquidChrome: "Liquid Chrome"
        default: rawValue
        }
    }
    /// Its name in the app's assets; nil for the main one.
    var assetName: String? { self == .standard ? nil : "AppIcon-\(rawValue)" }
    /// Preview image in `IconPreviews.xcassets` for illustrated editions; nil for colour icons drawn in code.
    var previewImageName: String? { Self.editions.contains(self) ? "AppIconPreview-\(rawValue)" : nil }

    var colours: [Color] {
        let hexes = switch self {
        case .standard: ["#2A2A2A", "#050505"]
        case .light: ["#FFFFFF", "#E4E4E8"]
        case .black: ["#000000", "#000000"]
        case .blue: ["#3D8BFF", "#1246C8"]
        case .teal: ["#2CC7B8", "#0A6E78"]
        case .purple: ["#9A6BFF", "#4B1FB8"]
        case .pink: ["#FF6FA5", "#C41E63"]
        case .orange: ["#FFA03C", "#DD4A12"]
        case .green: ["#4CCB6B", "#12733A"]
        default: ["#2A2A2A", "#050505"]
        }
        return hexes.map { Color(PageColor.color(hex: $0) ?? .black) }
    }

    var mark: Color { self == .light ? Color(white: 0.1) : .white }

    @MainActor
    static var current: AppIcon {
        let name = UIApplication.shared.alternateIconName
        return allCases.first { $0.assetName == name } ?? .standard
    }
}

/// Settings → Appearance → App Icon.
struct AppIconSettings: View {
    @State private var current = AppIcon.current
    private let columns = [GridItem(.adaptive(minimum: 92, maximum: 130), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                section("Classic", icons: AppIcon.classic)
                section("Editions", icons: AppIcon.editions)
            }
            .padding(20)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(_ title: String, icons: [AppIcon]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.leading, 4)
            LazyVGrid(columns: columns, spacing: 22) {
                ForEach(icons) { icon in
                    PictureChoice(title: icon.title, selected: icon == current, radius: 19) { choose(icon) } picture: {
                        AppIconPicture(icon: icon).aspectRatio(1, contentMode: .fit)
                    }
                    .frame(maxWidth: 92)
                }
            }
        }
    }

    private func choose(_ icon: AppIcon) {
        guard icon != current else { return }
        Task {
            do {
                try await UIApplication.shared.setAlternateIconName(icon.assetName)
                current = icon
            } catch {
                await PromptPresenter.present(Prompt(symbol: "exclamationmark.triangle.fill", title: "The icon couldn’t be changed",
                                                     message: error.localizedDescription, confirmTitle: "OK"))
            }
        }
    }
}

struct AppIconPicture: View {
    let icon: AppIcon

    var body: some View {
        if let preview = icon.previewImageName {
            Image(preview)
                .resizable()
                .scaledToFill()
                .clipped()
        } else {
            LinearGradient(colors: icon.colours, startPoint: .top, endPoint: .bottom)
                .overlay {
                    GeometryReader { geometry in
                        // Where the mark is on the icon itself.
                        let width = geometry.size.width * 0.63
                        LogoMark().fill(icon.mark)
                            .frame(width: width, height: width * LogoMark.size.height / LogoMark.size.width)
                            .offset(x: geometry.size.width * 0.184, y: geometry.size.height * 0.23)
                    }
                }
        }
    }
}
