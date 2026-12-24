import Foundation

/// What other browsers call themselves by now, for sites and extension stores that ask.
enum BrowserVersions {
    static var chromeUserAgent: String {
        let major = chromeMajorVersion()
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(major).0.0.0 Safari/537.36"
    }

    /// What Edge on a Mac sends. Only Edge Add-ons gets it (desktop's `SiteSettings.resolvedUserAgent`).
    static var edgeUserAgent: String {
        "\(chromeUserAgent) Edg/\(chromeMajorVersion()).0.0.0"
    }

    static var firefoxUserAgent: String {
        let major = currentMajorVersion(known: 144, releasedOn: (2025, 10, 14))
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:\(major).0) Gecko/20100101 Firefox/\(major).0"
    }

    /// Chrome's major version on a date, for its user agent and what Tuff tells the Chrome Web
    /// Store. Chrome shipped every four weeks up to 153 (8 Sep 2026) and every two weeks since
    /// (154 on 22 Sep). A version counts from a week after its release day: rollouts take days
    /// and a release can slip, and a version that doesn't exist yet looks odder to sites than
    /// one a week behind.
    static func chromeMajorVersion(now: Date = Date()) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        guard let twoWeekly = calendar.date(from: DateComponents(year: 2026, month: 9, day: 8)), now >= twoWeekly else {
            return currentMajorVersion(known: 142, releasedOn: (2025, 10, 28), now: now)
        }
        let days = calendar.dateComponents([.day], from: twoWeekly, to: now).day ?? 0
        return 153 + max(0, days - 7) / 14
    }

    /// Firefox ships a new major version every four weeks (and Chrome did until September
    /// 2026). Counting on from a known release keeps the user agents current; a fixed version a
    /// year old gets "please update your browser" banners and old-browser fallbacks from sites.
    static func currentMajorVersion(known: Int, releasedOn date: (year: Int, month: Int, day: Int), now: Date = Date()) -> Int {
        let calendar = Calendar(identifier: .gregorian)
        guard let released = calendar.date(from: DateComponents(year: date.year, month: date.month, day: date.day)),
              let days = calendar.dateComponents([.day], from: released, to: now).day, days > 0 else { return known }
        return known + days / 28
    }
}
