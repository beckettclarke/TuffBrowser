import PhotosUI
import SwiftUI

/// Behind the start screen.
enum StartBackground: String, Codable, CaseIterable, Identifiable {
    case plain, space, photo
    var id: String { rawValue }

    var title: String {
        switch self {
        case .plain: "Plain"
        case .space: "Space’s Colour"
        case .photo: "Photo"
        }
    }
}

/// The user's photo for the start screen, kept as big as a screen needs.
@MainActor
@Observable
final class StartPhoto {
    static let shared = StartPhoto()

    private(set) var image: UIImage?
    @ObservationIgnored private let file: URL

    init(file: URL = Paths.appSupport.appendingPathComponent("start-photo.jpg")) {
        self.file = file
        image = UIImage(contentsOfFile: file.path)
    }

    /// False if it isn't a picture.
    func set(_ data: Data) async -> Bool {
        guard let full = UIImage(data: data) else { return false }
        let scale = min(1, 2800 / max(full.size.width * full.scale, full.size.height * full.scale))
        let size = CGSize(width: full.size.width * full.scale * scale, height: full.size.height * full.scale * scale)
        guard let small = await full.byPreparingThumbnail(ofSize: size), let jpeg = small.jpegData(compressionQuality: 0.85),
              (try? jpeg.write(to: file, options: .atomic)) != nil else { return false }
        image = small
        return true
    }
}

/// Settings → Appearance → Start Screen.
struct StartScreenSettings: View {
    @Bindable var settings: AppSettings
    @State private var picked: PhotosPickerItem?

    var body: some View {
        List {
            Section {
                Toggle(UIDevice.current.userInterfaceIdiom == .phone ? "Pinned Tabs" : "Favourites", isOn: $settings.startShowsPins)
                Toggle("Recently Closed", isOn: $settings.startShowsClosed)
                Toggle("Tabs from Other Devices", isOn: $settings.startShowsDevices)
            } header: { Text("Show") } footer: {
                Text("The start screen is there when no tab is open. With nothing chosen, or nothing to show, it has Tuff’s mark.")
            }
            Section("Background") {
                Picker("Background", selection: $settings.startBackground) {
                    ForEach(StartBackground.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if settings.startBackground == .photo {
                    let image = StartPhoto.shared.image
                    PhotosPicker(selection: $picked, matching: .images) {
                        HStack {
                            Text(image == nil ? "Choose a Photo…" : "Change Photo…")
                            Spacer()
                            if let image {
                                Image(uiImage: image).resizable().scaledToFill()
                                    .frame(width: 44, height: 60)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Start Screen")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                if let data, await StartPhoto.shared.set(data) { return Haptics.success() }
                await PromptPresenter.present(Prompt(symbol: "photo", title: "The photo couldn’t be used",
                                                     message: "It may not have downloaded from iCloud yet. Try another one, or try again later.", confirmTitle: "OK"))
            }
        }
    }
}
