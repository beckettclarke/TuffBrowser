import SwiftUI

/// Which of another browser's profiles to import: one, several or all (Settings › Import and the welcome screen).
/// One goes where the import is headed; several each get a Tuff profile and a space of their own.
struct ImportProfilePicker: View {
    let profiles: [BrowserProfile]
    @Binding var chosen: Set<BrowserProfile>
    /// Where a profile imported alone goes.
    let destination: String

    private var allChosen: Bool { chosen.count == profiles.count }

    private var detail: String {
        switch chosen.count {
        case 0: "Choose at least one."
        case 1: "Goes into your “\(destination)” profile. Choose more to give each a profile and space of its own."
        default: "Each gets a Tuff profile and space of its own, or joins the profile that already has its name."
        }
    }

    var body: some View {
        let names = BrowserImporter.destinationNames(for: profiles)
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Profiles", detail: detail, symbol: "person.crop.circle") {
                Button(allChosen ? "Deselect All" : "Select All") { chosen = allChosen ? [] : Set(profiles) }
                    .buttonStyle(TuffButtonStyle())
            }
            ChipFlow(spacing: 6) {
                ForEach(profiles) { profile in
                    KindChip(title: names[profile.id] ?? profile.name, symbol: "person.fill", on: chosen.contains(profile)) {
                        if chosen.contains(profile) { chosen.remove(profile) } else { chosen.insert(profile) }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }
}
