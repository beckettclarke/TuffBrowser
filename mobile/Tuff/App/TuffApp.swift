import SwiftUI

@main
struct TuffApp: App {
    @State private var browser = Browser()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(browser)
                .task { browser.launch() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the foreground: everything goes to disk now, as iOS may end the app unannounced.
            if phase == .background { browser.saveEverything() }
        }
    }
}
