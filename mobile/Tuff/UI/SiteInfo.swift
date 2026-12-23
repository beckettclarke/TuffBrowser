import SwiftUI
import WebKit

/// The lock in the page menu: how the page is connected, what the site may use and what it has stored.
struct SiteInfo: View {
    @Environment(\.dismiss) private var dismiss
    let tab: WebTab
    let url: URL
    @State private var certificate: PageCertificate?
    @State private var records: [WKWebsiteDataRecord]?

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                if let certificate {
                    Section("Certificate") {
                        LabeledContent("Issued to", value: certificate.subject)
                        if let issuer = certificate.issuer { LabeledContent("Issued by", value: issuer) }
                        if let expires = certificate.expires {
                            LabeledContent("Expires") { Text(expires, format: .dateTime.day().month().year()) }
                        }
                    }
                }
                Section {
                    permission("Camera", symbol: "video", .camera)
                    permission("Microphone", symbol: "mic", .microphone)
                } footer: { Text("Changes apply the next time the site asks.") }
                Section {
                    Button("Delete Cookies and Data", role: .destructive) { Task { await deleteData() } }
                        .disabled(records?.isEmpty ?? true)
                } footer: {
                    if let records { Text(Self.summary(of: records)) }
                }
            }
            .navigationTitle(url.displayHost)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", role: .confirm) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            certificate = tab.loadedWebView?.serverTrust.flatMap(PageCertificate.init)
            await findRecords()
        }
    }

    private var header: some View {
        let secure = tab.isSecure
        return HStack(spacing: 13) {
            Image(systemName: secure ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(secure ? .green : .orange)
                .frame(width: 44, height: 44)
                .background((secure ? Color.green : .orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(secure ? "Secure connection" : "Not a secure connection").font(.system(size: 17, weight: .semibold))
                Text(secure ? "What you send to this site is encrypted."
                     : "Others on the network could see or change what you send to this site.")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private func permission(_ title: String, symbol: String, _ kind: SiteOptions.Capture) -> some View {
        Picker(selection: Binding { tab.siteOptions.allows(kind, on: url) } set: { tab.siteOptions.setAllows(kind, $0, for: url) }) {
            Text("Ask").tag(Bool?.none)
            Text("Allow").tag(Bool?.some(true))
            Text("Don’t Allow").tag(Bool?.some(false))
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    // MARK: Stored data

    private var store: WKWebsiteDataStore? { tab.loadedWebView?.configuration.websiteDataStore }

    /// WebKit keeps a site's data under its registrable domain.
    private func findRecords() async {
        guard let store, let host = url.host(percentEncoded: false)?.lowercased() else { return }
        let all = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        records = all.filter { Self.covers($0.displayName, host: host) }
    }

    static func covers(_ name: String, host: String) -> Bool {
        let name = name.lowercased()
        return host == name || host.hasSuffix("." + name)
    }

    static func summary(of records: [WKWebsiteDataRecord]) -> String {
        let types = Set(records.flatMap(\.dataTypes))
        if types.isEmpty { return "This site has stored nothing." }
        let cookies = types.contains(WKWebsiteDataTypeCookies)
        let others = types.subtracting([WKWebsiteDataTypeCookies]).isEmpty == false
        let what = [cookies ? "cookies" : nil, others ? "site data" : nil].compactMap { $0 }.joined(separator: " and ")
        return "This site has stored \(what)."
    }

    private func deleteData() async {
        guard let store, let found = records, await PromptPresenter.present(Prompt(
            symbol: "trash.fill", title: "Delete \(url.displayHost)’s data?",
            message: "Its cookies and stored data go, which signs you out of it.", confirmTitle: "Delete", destructive: true)) else { return }
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: found)
        await findRecords()
        tab.loadedWebView?.reload()
    }
}

/// The certificate a page came with.
struct PageCertificate {
    var subject: String
    var issuer: String?
    var expires: Date?

    init?(_ trust: SecTrust) {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        subject = SecCertificateCopySubjectSummary(leaf) as String? ?? "Unknown"
        issuer = chain.dropFirst().first.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        expires = SecCertificateCopyNotValidAfterDate(leaf) as Date?
    }
}
