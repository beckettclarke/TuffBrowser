import Foundation

/// Strips known marketing and cross-site tracking query parameters (`utm_*`, `fbclid`, `gclid`,
/// etc.) from web URLs, both on main-frame link navigations and on "Copy Clean Link".
enum TrackingParameters {
    /// Parameter prefixes stripped on every `http`/`https` site.
    private static let globalPrefixes: [String] = [
        "utm_", "mtm_", "pk_", "hsa_", "mc_", "oly_", "vero_", "_hs", "fb_action_",
    ]

    /// Exact lowercase parameter names stripped on every `http`/`https` site.
    private static let globalExact: Set<String> = [
        // Meta / Facebook / Instagram
        "fbclid", "fb_source", "fb_ref", "igshid", "igsh",
        // Google Ads / Analytics
        "gclid", "gbraid", "wbraid", "dclid", "gclsrc", "_ga", "_gl", "_gac", "srsltid",
        // Microsoft / Bing / Yandex / Twitter / TikTok / LinkedIn / Pinterest / Reddit
        "msclkid", "yclid", "_openstat", "twclid", "ttclid", "li_fat_id", "epik", "rdt_cid",
        // Email / CRM / affiliate / analytics click IDs
        "mkt_tok", "s_kwcid", "s_cid", "ef_id", "wickedid", "rb_clickid", "irclickid",
        "cjevent", "zanpid", "icid", "ncid", "_ke", "trk", "trackingid", "click_id",
        "aff_id", "scid", "guccounter", "guce_referrer", "guce_referrer_sig",
        "spm", "scm", "share_id", "ref_src", "ref_url",
    ]

    /// Host-scoped parameters that are tracking on specific domains but meaningful elsewhere.
    private static let hostSpecific: [(suffix: String, params: Set<String>)] = [
        ("youtube.com", ["si", "pp", "feature", "kw"]),
        ("youtu.be", ["si", "feature"]),
        ("spotify.com", ["si", "pt", "nd"]),
        ("twitter.com", ["s", "t"]),
        ("x.com", ["s", "t"]),
        ("amazon.com", ["tag", "ref_", "pf_rd_r", "pf_rd_p", "pf_rd_m", "pf_rd_s", "pf_rd_t", "pf_rd_i", "pd_rd_r", "pd_rd_w", "pd_rd_wg", "psc", "dib", "dib_tag", "qid", "sr"]),
        ("reddit.com", ["rdt", "share_id", "utm_name"]),
        ("substack.com", ["r", "triedRedirect"]),
        ("nytimes.com", ["smid", "smtyp"]),
    ]

    /// Returns a URL with tracking parameters removed, or `nil` if nothing changed.
    static func strip(from url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.percentEncodedQueryItems, !items.isEmpty else { return nil }
        let host = (components.host ?? "").lowercased()
        var extraForHost: Set<String> = []
        for rule in hostSpecific where host == rule.suffix || host.hasSuffix("." + rule.suffix) {
            extraForHost.formUnion(rule.params)
        }
        var removed = false
        let kept = items.filter { item in
            let name = (item.name.removingPercentEncoding ?? item.name).lowercased()
            if isTracking(name, extra: extraForHost) {
                removed = true
                return false
            }
            return true
        }
        guard removed else { return nil }
        components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return components.url
    }

    /// Always returns a URL (cleaned if any tracking parameters were present, else the original).
    static func cleaned(_ url: URL) -> URL {
        strip(from: url) ?? url
    }

    private static func isTracking(_ lowerName: String, extra: Set<String>) -> Bool {
        if globalExact.contains(lowerName) || extra.contains(lowerName) { return true }
        for prefix in globalPrefixes where lowerName.hasPrefix(prefix) { return true }
        return false
    }
}
