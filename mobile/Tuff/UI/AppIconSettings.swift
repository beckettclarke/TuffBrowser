import SwiftUI

/// The icons to choose from (`mobile/AppIcons`, drawn by `mobile/scripts/make-app-icons.py` with the same colours).
enum AppIcon: String, CaseIterable, Identifiable {
    case standard = "", light = "Light", black = "Black", blue = "Blue", teal = "Teal", purple = "Purple", pink = "Pink", orange = "Orange", green = "Green"
    var id: String { rawValue }

    var title: String { self == .standard ? "Tuff" : rawValue }
    /// Its name in the app's assets; nil for the main one.
    var assetName: String? { self == .standard ? nil : "AppIcon-\(rawValue)" }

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

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92, maximum: 130), spacing: 12)], spacing: 22) {
                ForEach(AppIcon.allCases) { icon in
                    PictureChoice(title: icon.title, selected: icon == current, radius: 19) { choose(icon) } picture: {
                        AppIconPicture(icon: icon).aspectRatio(1, contentMode: .fit)
                    }
                    .frame(maxWidth: 92)
                }
            }
            .padding(20)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("App Icon")
        .navigationBarTitleDisplayMode(.inline)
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
