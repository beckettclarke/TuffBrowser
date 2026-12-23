import AppIntents
import SwiftUI
import WidgetKit

@main
struct TuffWidgets: WidgetBundle {
    var body: some Widget {
        SearchWidget()
        FavouritesWidget()
        NewTabControl()
        IncognitoControl()
        VoiceControl()
    }
}

private struct SitesEntry: TimelineEntry {
    var date = Date()
    var sites: [WidgetSite]

    static let sample = SitesEntry(sites: ["Wikipedia", "YouTube", "GitHub", "Maps", "News", "Mail", "Weather", "Music"].map {
        WidgetSite(title: $0, url: URL(string: "https://\($0.lowercased()).com")!)
    })
}

/// Tuff has the widgets drawn again when the favourites change; nothing in them goes stale by itself.
private struct SitesProvider: TimelineProvider {
    func placeholder(in context: Context) -> SitesEntry { .sample }
    func getSnapshot(in context: Context, completion: @escaping (SitesEntry) -> Void) {
        let sites = WidgetSite.load()
        completion(sites.isEmpty && context.isPreview ? .sample : SitesEntry(sites: sites))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<SitesEntry>) -> Void) {
        completion(Timeline(entries: [SitesEntry(sites: WidgetSite.load())], policy: .never))
    }
}

/// The Home Screen's and Lock Screen's way into a search.
struct SearchWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "search", provider: SitesProvider()) { _ in
            SearchWidgetView().containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Search")
        .description("Search or open a page.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

private struct SearchWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                LogoMark().fill().aspectRatio(LogoMark.size.width / LogoMark.size.height, contentMode: .fit).frame(width: 26)
            }
            .widgetURL(Arrival.newTab.link)
        case .accessoryRectangular:
            HStack(spacing: 8) {
                LogoMark().fill().aspectRatio(LogoMark.size.width / LogoMark.size.height, contentMode: .fit).frame(width: 20)
                Text("Search").font(.headline)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
            .background { AccessoryWidgetBackground().clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)) }
            .widgetURL(Arrival.newTab.link)
        default:
            VStack(alignment: .leading, spacing: 10) {
                LogoMark().fill(.tint).aspectRatio(LogoMark.size.width / LogoMark.size.height, contentMode: .fit).frame(width: 34)
                    .padding(.leading, 2)
                Spacer(minLength: 0)
                SearchPill()
                HStack(spacing: 10) {
                    RoundButton(symbol: "sunglasses", label: "New Incognito Tab", intent: NewIncognitoTabIntent())
                    RoundButton(symbol: "mic", label: "Search by Voice", intent: VoiceSearchIntent())
                }
            }
        }
    }
}

/// A search, and the favourites of the space Tuff last showed.
struct FavouritesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "favourites", provider: SitesProvider()) { entry in
            FavouritesWidgetView(sites: entry.sites).containerBackground(.background, for: .widget)
        }
        .configurationDisplayName("Favourites")
        .description("Your favourite sites, and a search.")
        .supportedFamilies([.systemMedium])
    }
}

private struct FavouritesWidgetView: View {
    let sites: [WidgetSite]

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                SearchPill()
                RoundButton(symbol: "sunglasses", label: "New Incognito Tab", intent: NewIncognitoTabIntent()).frame(width: 54)
                RoundButton(symbol: "mic", label: "Search by Voice", intent: VoiceSearchIntent()).frame(width: 54)
            }
            if sites.isEmpty {
                Text("Add favourites in Tuff to have them here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(sites.prefix(5)) { site in
                        Link(destination: Arrival.open(site.url).link ?? site.url) { SiteTile(site: site) }
                    }
                    // As wide as they'd be with all five there.
                    ForEach(sites.count..<max(5, sites.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
            }
        }
    }
}

private struct SiteTile: View {
    let site: WidgetSite

    var body: some View {
        VStack(spacing: 5) {
            Group {
                if let image = site.icon.flatMap(UIImage.init(data:)) {
                    Image(uiImage: image).resizable().widgetAccentedRenderingMode(.fullColor).scaledToFit()
                        .frame(width: 26, height: 26)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Text(site.title.prefix(1).uppercased()).font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.primary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            Text(site.title).font(.system(size: 11)).foregroundStyle(Color.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(site.title)
    }
}

private struct SearchPill: View {
    var body: some View {
        Button(intent: NewTabIntent()) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .semibold))
                Text("Search").font(.system(size: 15, weight: .medium)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 13)
            .frame(height: 42)
            .background(.fill.tertiary, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct RoundButton<Action: AppIntent>: View {
    let symbol: String
    let label: String
    let intent: Action

    var body: some View {
        Button(intent: intent) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 42)
                .background(.fill.tertiary, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: Control Center, the Lock Screen's buttons and the Action button

struct NewTabControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "new-tab") {
            ControlWidgetButton(action: NewTabIntent()) { Label("Search in Tuff", systemImage: "magnifyingglass") }
        }
        .displayName("Search in Tuff")
    }
}

struct IncognitoControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "incognito") {
            ControlWidgetButton(action: NewIncognitoTabIntent()) { Label("Incognito Tab", systemImage: "sunglasses") }
        }
        .displayName("Incognito Tab")
    }
}

struct VoiceControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "voice") {
            ControlWidgetButton(action: VoiceSearchIntent()) { Label("Search by Voice", systemImage: "mic") }
        }
        .displayName("Search by Voice")
    }
}
