import AppKit
import SwiftUI

/// Settings → Websites → Web apps: the apps this Tuff installed, to open or remove.
struct WebAppsGroup: View {
    @State private var apps: [WebAppInstaller.Installed] = []

    var body: some View {
        SettingsGroup(
            title: "Web apps",
            footer: "Install a site with File → Install Page as App… It gets a window and a Dock icon of its own, "
                + "and keeps its own sign-ins and site data. Apps are in Applications → \(WebAppInstaller.folder.lastPathComponent)."
        ) {
            if apps.isEmpty {
                SettingsRow(title: "No web apps installed", symbol: "app.dashed")
            } else {
                ForEach(apps) { app in
                    HStack(spacing: 12) {
                        Image(nsImage: app.icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.config.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.92))
                            Text(Self.label(for: app.config.scope))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.primary.opacity(0.48))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 12)
                        IconButton(symbol: "folder", size: 12, side: 26, help: "Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([app.bundle])
                        }
                        Button("Open") { WebAppInstaller.open(app, url: nil) }
                            .buttonStyle(TuffButtonStyle())
                        Button("Uninstall…") {
                            Task { @MainActor in
                                if await WebAppInstaller.uninstall(app) { reload() }
                            }
                        }
                        .buttonStyle(TuffButtonStyle(kind: .destructive))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 48)
                }
            }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload() }
    }

    private func reload() { apps = WebAppInstaller.installed() }

    /// "mail.example.com/mail/" for a scope, without the scheme.
    static func label(for scope: String) -> String {
        guard let url = URL(string: scope), let host = url.host else { return scope }
        let path = url.path == "/" ? "" : url.path
        return host + path
    }
}
