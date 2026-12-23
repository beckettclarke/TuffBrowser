import SwiftUI

/// Settings → Sync: turning on iCloud or signing in to a Mozilla account, what syncs, and the other devices.
struct SyncPage: View {
    @Environment(BrowserState.self) private var state
    /// Mozilla's.
    @State private var sync = SyncManager.shared
    @State private var cloud = SyncManager.icloud

    var body: some View {
        SettingsPage(title: "Sync", subtitle: "Your bookmarks, history, passwords, tabs and spaces on all your devices.") {
            if cloud.isSignedIn {
                cloudAccountGroup
            } else if TuffCloud.isAvailable {
                cloudGroup
            }
            if let account = sync.account { accountGroup(account) } else { signInGroup }
            if Sync.isSignedIn {
                kindsGroup
                devicesGroup
            } else {
                googleGroup
            }
        }
    }

    // MARK: iCloud

    private var cloudGroup: some View {
        SettingsGroup(
            title: "iCloud",
            footer: "Tuff’s data is encrypted and kept in your own iCloud storage. To sync with Firefox or Zen as well, sign in to a Mozilla account below: both work at the same time."
        ) {
            HStack(spacing: 12) {
                Image(systemName: "icloud.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.blue.gradient))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync with iCloud")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Keep Tuff the same on all your Apple devices, with nothing to sign in to. Changes show up within seconds.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(cloud.finishingSignIn ? "Turning On…" : "Turn On") { cloud.turnOnCloud() }
                    .buttonStyle(TuffButtonStyle(kind: .prominent))
                    .disabled(cloud.finishingSignIn)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .settingsAnchor("Sync with iCloud")
            if case .failed(let message) = cloud.status {
                SettingsRow(title: "Sync is off", detail: message, symbol: "exclamationmark.triangle.fill") { EmptyView() }
            }
        }
    }

    private var cloudAccountGroup: some View {
        SettingsGroup {
            SettingsRow(title: "iCloud", detail: "Syncing with your Apple devices", symbol: "icloud.fill") {
                Button("Turn Off…") { Task { await turnOffCloud() } }
                    .buttonStyle(TuffButtonStyle())
            }
            SettingsRow(title: "Status", detail: status(of: cloud), symbol: statusSymbol(of: cloud)) {
                Button("Sync Now") { cloud.syncNow() }
                    .buttonStyle(TuffButtonStyle())
                    .disabled(cloud.status == .syncing || cloud.finishingSignIn)
            }
            if cloud.waitingForPasswordsKey {
                SettingsRow(
                    title: "Passwords are waiting for iCloud Keychain",
                    detail: "Their key travels through iCloud Keychain. Turn on Passwords & Keychain in System Settings → your name → iCloud on each device, then sync again.",
                    symbol: "key.slash"
                ) { EmptyView() }
            }
            SettingsRow(title: "Delete from iCloud", detail: "Removes everything Tuff synced from your iCloud storage.", symbol: "trash") {
                Button("Delete…") { Task { await deleteCloudData() } }
                    .buttonStyle(TuffButtonStyle())
            }
        }
    }

    // MARK: Signed out

    private var signInGroup: some View {
        SettingsGroup(
            title: "Mozilla account",
            footer: "Works with Firefox, Zen and other browsers built on Firefox, and with Tuff on your other Macs. Everything is end-to-end encrypted with your account’s key, so Mozilla can’t read it."
        ) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.orange.gradient))
                VStack(alignment: .leading, spacing: 2) {
                    Text(sync.finishingSignIn ? "Signing in…" : "Sync with Firefox and Zen")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Sign in on Mozilla’s page, in a new tab. Make an account there if you don’t have one.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button("Sign In…") { sync.beginSignIn() }
                    .buttonStyle(TuffButtonStyle(kind: .prominent))
                    .disabled(sync.finishingSignIn)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .settingsAnchor("Sign in to sync")
            if case .failed(let message) = sync.status {
                SettingsRow(title: "Couldn’t sign in", detail: message, symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    private var googleGroup: some View {
        SettingsGroup(
            title: "Google account",
            footer: "Chrome sync only works in Chrome itself: Google doesn’t let other browsers use it. Import brings over Chrome’s bookmarks, history and passwords instead."
        ) {
            SettingsRow(title: "Bring over what’s in Chrome", symbol: "square.and.arrow.down") {
                SettingsLink(title: "Import", tab: .importData)
            }
        }
    }

    // MARK: Signed in

    private func accountGroup(_ account: MozillaAccountState) -> some View {
        SettingsGroup {
            SettingsRow(
                title: account.displayName ?? (account.email.isEmpty ? "Mozilla account" : account.email),
                detail: account.displayName != nil && !account.email.isEmpty ? account.email : "Mozilla account",
                symbol: "person.crop.circle.fill"
            ) {
                Button("Sign Out…") { Task { await signOut() } }
                    .buttonStyle(TuffButtonStyle())
            }
            SettingsRow(title: "Status", detail: status(of: sync), symbol: statusSymbol(of: sync)) {
                if sync.needsSignIn {
                    Button("Sign In Again…") { sync.beginSignIn() }
                        .buttonStyle(TuffButtonStyle(kind: .prominent))
                } else {
                    Button("Sync Now") { sync.syncNow() }
                        .buttonStyle(TuffButtonStyle())
                        .disabled(sync.status == .syncing || sync.finishingSignIn)
                }
            }
        }
    }

    private func status(of sync: SyncManager) -> String {
        if sync.finishingSignIn { return "Setting up your account…" }
        switch sync.status {
        case .syncing: return "Syncing…"
        case .failed(let message): return message
        case .idle:
            guard let date = sync.lastSynced else { return "Not synced yet." }
            return "Last synced " + date.formatted(.relative(presentation: .named)) + "."
        }
    }

    private func statusSymbol(of sync: SyncManager) -> String {
        if case .failed = sync.status { return "exclamationmark.triangle.fill" }
        return "arrow.triangle.2.circlepath"
    }

    private var kindsGroup: some View {
        let _ = (sync.revision, cloud.revision)
        let lead = Sync.lead, zen = self.sync.isSignedIn
        let profiles = state.profiles
        return SettingsGroup(title: "What to sync", footer: "These are this Mac’s choices; your other devices keep their own.") {
            ForEach(SyncKind.allCases) { kind in
                SwitchRow(
                    title: kind.title, detail: zen ? kind.detail : kind.cloudDetail, symbol: kind.symbol,
                    isOn: Binding(get: { lead.isEnabled(kind) }, set: { Sync.setEnabled(kind, $0) })
                )
                if kind == .spaces, lead.isEnabled(.spaces) {
                    SwitchRow(
                        title: "Include open tabs",
                        detail: "Also sync each space’s open tabs, not just pinned tabs and favorites."
                            + (zen ? " In Zen, turn on “Include unpinned tabs” too." : ""),
                        symbol: "square.on.square",
                        isOn: Binding(get: { lead.includesOpenTabs }, set: { Sync.setIncludesOpenTabs($0) })
                    )
                }
            }
            if !profiles.isEmpty, Sync.needsProfile {
                // Sync's saved state was lost: no profile is assumed until one is chosen here.
                SettingsRow(title: "Profile", detail: "Choose whose bookmarks and history sync. Sync waits until you do.", symbol: "exclamationmark.triangle.fill") {
                    TuffMenu(
                        selection: Binding<UUID?>(get: { nil }, set: { if let id = $0 { Sync.setProfile(id) } }),
                        options: profiles.map { Optional($0.id) },
                        label: { id in id.flatMap { id in profiles.first { $0.id == id }?.name } ?? "Choose…" }
                    )
                }
            } else if profiles.count > 1, let first = profiles.first?.id {
                SettingsRow(title: "Profile", detail: "Whose bookmarks and history sync. Changing it merges that profile’s with what’s synced.") {
                    TuffMenu(
                        selection: Binding(get: { lead.profileID ?? first }, set: { Sync.setProfile($0) }),
                        options: profiles.map(\.id),
                        label: { id in profiles.first { $0.id == id }?.name ?? "Profile" }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var devicesGroup: some View {
        if Sync.lead.isEnabled(.tabs), !Sync.devices.isEmpty {
            SettingsGroup(title: "Your other devices", footer: "Their open tabs are in the History menu, under Tabs from Other Devices.") {
                ForEach(Sync.devices) { device in
                    SettingsRow(title: device.name, detail: device.tabs.count == 1 ? "1 tab open" : "\(device.tabs.count) tabs open", symbol: device.symbol)
                }
            }
        }
    }

    @MainActor
    private func signOut() async {
        var prompt = Prompt(
            symbol: "rectangle.portrait.and.arrow.right",
            title: "Sign Out of Sync?",
            message: "Tuff stops syncing with your Mozilla account and leaves its device list. Your bookmarks, history and passwords stay on this Mac.",
            confirmTitle: "Sign Out"
        )
        prompt.host = .settings
        guard await PromptPresenter.present(prompt) else { return }
        sync.signOut()
    }

    @MainActor
    private func turnOffCloud() async {
        var prompt = Prompt(
            symbol: "icloud.slash",
            title: "Turn Off iCloud Sync?",
            message: "This Mac stops syncing with iCloud. Your bookmarks, history, passwords and spaces stay on it, and in iCloud for your other devices.",
            confirmTitle: "Turn Off"
        )
        prompt.host = .settings
        guard await PromptPresenter.present(prompt) else { return }
        cloud.signOut()
    }

    @MainActor
    private func deleteCloudData() async {
        var prompt = Prompt(
            symbol: "trash.fill",
            title: "Delete Tuff’s Data from iCloud?",
            message: "Everything Tuff synced is deleted from your iCloud storage, and iCloud sync turns off on all your devices. What’s on each device stays there.",
            confirmTitle: "Delete"
        )
        prompt.destructive = true
        prompt.host = .settings
        guard await PromptPresenter.present(prompt) else { return }
        do {
            try await cloud.deleteCloudData()
        } catch {
            var failed = Prompt(symbol: "exclamationmark.icloud", title: "Couldn’t Delete It", message: error.localizedDescription, confirmTitle: "OK")
            failed.host = .settings
            await PromptPresenter.present(failed)
        }
    }
}

extension SyncKind {
    var detail: String {
        switch self {
        case .bookmarks: "Your bookmarks bar, and Firefox’s Bookmarks Menu, Other Bookmarks and Mobile Bookmarks."
        case .history: "Pages you visit. Clearing all history here doesn’t clear it on other devices."
        case .passwords: "Saved sign-ins, end-to-end encrypted with your account’s key."
        case .tabs: "See the tabs open on your other devices in the History menu, and let them see yours."
        case .spaces: "Your spaces, pinned tabs, folders and favorites, kept the same as Zen’s sidebar. Zen’s containers match profiles by name."
        case .extensionStorage: "Settings extensions save in storage.sync, kept in sync across your devices."
        }
    }

    /// `detail` for iCloud, which only other copies of Tuff share.
    var cloudDetail: String {
        switch self {
        case .bookmarks: "Everything in your bookmarks bar and its folders."
        case .history: "Pages you visit. Clearing all history here doesn’t clear it on other devices."
        case .passwords: "Saved sign-ins, end-to-end encrypted with a key only your iCloud Keychain has."
        case .tabs: detail
        case .spaces: "Your spaces, pinned tabs, folders and favorites. Profiles match by name."
        case .extensionStorage: detail
        }
    }
}
