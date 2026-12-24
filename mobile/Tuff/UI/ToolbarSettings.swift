import SwiftUI

/// Settings → Appearance → Toolbar: the bar at the bottom, shown as it will be.
struct ToolbarSettings: View {
    @Environment(Browser.self) private var browser
    @Bindable var settings: AppSettings

    var body: some View {
        List {
            Section {
                BarRow()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .listRowInsets(EdgeInsets())
            } footer: {
                if UIDevice.current.userInterfaceIdiom == .pad { Text("On an iPad, Tuff has this bar in narrow windows.") }
            }
            Section {
                Picker("When You Scroll", selection: $settings.barScrolling) {
                    ForEach(BarScrolling.allCases) { Text($0.title).tag($0) }
                }
            } footer: { Text(settings.barScrolling.summary) }
        }
        .navigationTitle("Toolbar")
        .navigationBarTitleDisplayMode(.inline)
    }
}
