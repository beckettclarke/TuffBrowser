import AppKit

/// Menu commands for web apps: installing a page as one (in Tuff), and a web app's own.
extension AppDelegate {
    /// File → Install Page as App…
    @objc func installAsApp(_ sender: Any?) {
        let state = self.state
        guard let tab = state.selectedTab else { return }
        Task { @MainActor in await WebAppInstaller.install(from: tab, in: state) }
    }

    /// A web app's File → Open Page in Tuff.
    @objc func openPageInTuff(_ sender: Any?) {
        if let url = state.selectedTab?.url { WebAppMode.openInBrowser([url]) }
    }

    /// A web app's "Open Tuff".
    @objc func openTuff(_ sender: Any?) {
        guard let host = WebAppMode.hostURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: host, configuration: configuration)
    }

    @objc func uninstallWebApp(_ sender: Any?) {
        Task { @MainActor in await WebAppMode.uninstallSelf() }
    }

    /// A web app's Go → Home: its start page.
    @objc func goWebAppHome(_ sender: Any?) {
        if let start = WebAppMode.current?.start { state.openWebAppPage(start) }
    }
}
