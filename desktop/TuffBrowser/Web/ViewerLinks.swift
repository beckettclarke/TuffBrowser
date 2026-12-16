import AppKit

/// Links clicked in Tuff's own viewers (PDF, Reader). Their documents come from websites, but
/// Tuff opens what is clicked there itself, without the checks WebKit makes on a page's own
/// navigations: a `tuff://` page would load as Tuff's own, and so would a local file or another
/// app's URL scheme. So only web addresses go to a tab.
enum ViewerLinks {
    /// Whether `link` may open in a tab (http and https). Mail and phone links are handed to
    /// their apps here instead; anything else is dropped.
    static func opensInTab(_ link: URL) -> Bool {
        switch link.scheme?.lowercased() {
        case "http", "https":
            return true
        case "mailto", "tel":
            NSWorkspace.shared.open(link)
            return false
        default:
            return false
        }
    }
}
