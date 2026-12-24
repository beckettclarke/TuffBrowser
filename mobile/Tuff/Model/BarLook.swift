import SwiftUI
import UIKit

/// What the bar and the panels are made of (Settings).
enum BarStyle: String, Codable, CaseIterable, Identifiable {
    case glass, solid, seamless
    var id: String { rawValue }

    var title: String {
        switch self {
        case .glass: "Glass"
        case .solid: "Solid"
        case .seamless: "Seamless"
        }
    }

    var summary: String {
        switch self {
        case .glass: "The page shows through, blurred, with a touch of the space’s colour."
        case .solid: "The space’s colour, flat."
        case .seamless: "The colour of the page’s own header, so the bar and the page run together."
        }
    }
}

/// What the bar does as the page scrolls (Settings).
enum BarScrolling: String, Codable, CaseIterable, Identifiable {
    case tuck, hide, stay
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tuck: "Leaves a Strip"
        case .hide: "Hides Completely"
        case .stay: "Stays"
        }
    }

    var summary: String {
        switch self {
        case .tuck: "Scrolling down tucks the bar away to a strip. Scroll up or tap the strip to bring it back."
        case .hide: "Scrolling down gives the page the whole screen. Scroll up to bring the bar back."
        case .stay: "The bar is always there."
        }
    }
}

/// What swiping along the bar does (Settings).
enum SwipeAcross: String, Codable, CaseIterable, Identifiable {
    case tabs, history, nothing
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tabs: "Switch Tabs"
        case .history: "Go Back or Forward"
        case .nothing: "Nothing"
        }
    }
}

/// And swiping up from it.
enum SwipeUp: String, Codable, CaseIterable, Identifiable {
    case tabs, search, menu, nothing
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tabs: "Show Tabs"
        case .search: "New Search"
        case .menu: "Page Menu"
        case .nothing: "Nothing"
        }
    }
}

enum Appearance: String, Codable, CaseIterable, Identifiable {
    case system, light, dark, matchSpace
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        case .matchSpace: "Match Space"
        }
    }
}

/// The colour of switches, ticks and the loading line (Settings).
enum Accent {
    /// The system's blue; the space's own colour; or else a colour's hex.
    static let standard = "", space = "space"
    static let presets = ["#E5484D", "#E8730C", "#C99700", "#2E9E4F", "#0E9AA7", "#7C5CFF", "#D6409F", "#8E8E93"]
}

/// The style worked out for what's showing now.
struct BarLook: Equatable {
    /// Flat, or nil for glass.
    var fill: UIColor?
    /// Over the glass, stronger lower down.
    var wash: UIColor
    /// How much of the wash there is at the bottom.
    var washStrength = PanelGlass.wash
    /// Whether what's on it has to be for a dark or a light surface; nil to go with the app.
    var style = UIUserInterfaceStyle.unspecified
}

extension Browser {
    var barLook: BarLook {
        let wash = isIncognito ? .clear : space.tint
        switch settings.barStyle {
        case .glass: return BarLook(wash: wash, washStrength: PanelGlass.wash * settings.tintStrength)
        case .solid: return BarLook(fill: chrome, wash: wash)
        case .seamless:
            guard let color = shownTab?.pageColor else { return BarLook(fill: .systemBackground, wash: wash) }
            return BarLook(fill: color, wash: wash, style: PageColor.brightness(color) < 0.5 ? .dark : .light)
        }
    }

    /// The Solid style's bar, and what's around the page in a wide window.
    var chrome: UIColor {
        if isIncognito { return settings.trueBlack ? .black : UIColor(white: 0.12, alpha: 1) }
        let surface = space.surface(strength: settings.tintStrength)
        return settings.trueBlack ? UIColor { $0.userInterfaceStyle == .dark ? .black : surface.resolvedColor(with: $0) } : surface
    }

    /// Around the page behind the search, and a phone's cards.
    var surround: UIColor { settings.trueBlack ? .black : PanelGlass.surround }

    /// Nil for the system's.
    var accent: UIColor? {
        switch settings.accent {
        case Accent.standard: return nil
        // Deep enough on white for white text to be read on it.
        case Accent.space:
            guard let onLight = space.shade(saturation: 1, brightness: 0.62) else { return nil }
            let onDark = space.shade(saturation: 0.7, brightness: 0.85) ?? onLight
            return UIColor { $0.userInterfaceStyle == .dark ? onDark : onLight }
        default: return PageColor.color(hex: settings.accent)
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        if isIncognito { return .dark }
        switch settings.appearance {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        case .matchSpace: return space.interfaceStyle
        }
    }
}

extension Space {
    /// Dark for a dark colour, light for a light one: what "Match Space" goes by.
    var interfaceStyle: UIUserInterfaceStyle {
        PageColor.color(hex: colorHex).map { PageColor.brightness($0) < 0.5 ? .dark : .light } ?? .unspecified
    }

    /// The space's colour, bright enough to tell on glass or a white page.
    var tint: UIColor { shade(saturation: 0.7, brightness: 0.95) ?? UIColor(Color.accentColor) }

    /// What the Solid style fills the bar with, with as much of the space's colour as Settings says: 1 as Tuff has it, 0 grey.
    func surface(strength: CGFloat = 1) -> UIColor {
        let light = shade(saturation: min(0.08 * strength, 1), brightness: 0.96) ?? .systemBackground, dark = backdrop(strength: strength)
        return UIColor { $0.userInterfaceStyle == .dark ? dark : light }
    }

    /// The colour's hue at another strength. A grey stays grey.
    func shade(saturation: CGFloat, brightness: CGFloat) -> UIColor? {
        guard let color = PageColor.color(hex: colorHex) else { return nil }
        var (h, s, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: min(s * 1.5, 1) * saturation, brightness: brightness, alpha: 1)
    }
}
