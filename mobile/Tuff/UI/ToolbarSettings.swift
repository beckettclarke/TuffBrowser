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
            Section("Buttons") {
                ActionPicker(title: "Left of +", selection: $settings.barLeft)
                ActionPicker(title: "Right of +", selection: $settings.barRight)
                Toggle("Tabs on the Right", isOn: $settings.barSwapped)
            }
            Section("Touch and Hold") {
                ActionPicker(title: "Tabs", selection: $settings.holdTabs)
                ActionPicker(title: "+", selection: $settings.holdPlus)
                ActionPicker(title: "Page Menu", selection: $settings.holdMenu)
            }
            Section("Swipes") {
                Picker("Along the Toolbar", selection: $settings.swipeAcross) {
                    ForEach(SwipeAcross.allCases) { Text($0.title).tag($0) }
                }
                Picker("Up from the Toolbar", selection: $settings.swipeUp) {
                    ForEach(SwipeUp.allCases) { Text($0.title).tag($0) }
                }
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

/// One of the things to do, or none.
struct ActionPicker: View {
    let title: String
    @Binding var selection: PageAction?

    var body: some View {
        Picker(title, selection: $selection) {
            Text("None").tag(PageAction?.none)
            ForEach(PageAction.forBar) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
        }
    }
}
