namespace Tuff.Model;

/// <summary>A page of Settings.</summary>
public sealed record SettingsPageInfo(string Id, string Title, string Symbol, string Keywords);

/// <summary>One setting that a search finds. `Title` is what the result says, `Anchor` the row it goes to ("group:" and a heading, or
/// none for the top of the page).</summary>
public sealed record SettingsEntry(string Page, string Title, string? Group, string? Anchor, string Terms)
{
    public string Location => SettingsIndex.Page(Page).Title + (Group is null ? "" : $" › {Group}");
}

/// <summary>What Settings holds, for its own search and the command bar's: the Mac's SettingsSearch.swift with what's on Windows.</summary>
public static class SettingsIndex
{
    public static readonly (string? Title, SettingsPageInfo[] Pages)[] Groups =
    [
        (null, [new("general", "General", "gearshape", "startup quit default browser"), new("sync", "Sync", "arrow.triangle.2.circlepath", "cloud mozilla firefox zen account sign in devices"),
            new("import", "Import", "square.and.arrow.down.on.square", "migrate switch from another browser"), new("backup", "Backup & Restore", "externaldrive", "export import save everything file restore")]),
        ("Appearance", [new("theme", "Theme", "paintpalette", "appearance look colour"), new("layout", "Layout", "rectangle.split.3x1", "sidebar tab position"), new("animations", "Animations", "sparkles", "motion loading")]),
        ("Browsing", [new("tabs", "Tabs", "square.on.square", ""), new("spaces", "Spaces & Profiles", "square.stack.3d.up", "workspaces"), new("search", "Search", "magnifyingglass", "search engine"),
            new("downloads", "Downloads", "arrow.down.circle", "files")]),
        ("Privacy", [new("privacy", "Privacy & Security", "hand.raised", "security"), new("passwords", "Passwords", "key", "logins sign in autofill"), new("autofill", "Addresses & Cards", "creditcard", "autofill contact payment"),
            new("websites", "Websites", "globe", "sites permissions content")]),
        ("Add-ons", [new("extensions", "Extensions", "puzzlepiece.extension", "add-ons plugins"), new("mods", "Mods", "wrench.and.screwdriver", "extras tweaks")]),
        (null, [new("shortcuts", "Shortcuts & Gestures", "keyboard", "keyboard keys hotkeys"), new("advanced", "Advanced", "slider.horizontal.3", "developer"), new("about", "About Tuff", "info.circle", "version")]),
    ];

    public static IEnumerable<SettingsPageInfo> Pages => Groups.SelectMany(g => g.Pages);
    /// <summary>A page inside one ("mods/bangs") counts as it.</summary>
    public static SettingsPageInfo Page(string id) => Pages.First(p => p.Id == id.Split('/')[0]);
    public static bool Has(string? id) => id is not null && Pages.Any(p => p.Id == id.Split('/')[0]);

    private static SettingsEntry Row(string title, string page, string? group, string terms, string? named = null) => new(page, named ?? title, group, title, terms);
    private static SettingsEntry Heading(string group, string page, string named, string terms) => new(page, named, group, "group:" + group, terms);

    /// <summary>Row titles here are those on the pages, or a result opens its page without going to the row (`settingscheck` in a debug
    /// script says which don't fit).</summary>
    public static readonly SettingsEntry[] Entries =
    [
        Row("Default browser", "general", "Default browser", "make default links other apps open"),
        Row("Reopen tabs", "general", "Startup & quitting", "restore session startup launch last windows"),
        Row("Ask before quitting", "general", "Startup & quitting", "confirm quit close"),

        Heading("From a file", "import", "Import bookmarks or passwords from a file", "html csv netscape chrome firefox safari edge 1password bitwarden zip cookies"),

        Heading("Automatic backups", "backup", "Automatic backups", "schedule daily weekly periodic local copies"),
        Heading("Back up", "backup", "Back up Tuff", "backup export everything file save tabs spaces profiles bookmarks history passwords cookies extensions settings protect password encrypt"),
        Heading("Restore", "backup", "Restore from a backup", "restore import file move computer migrate tuffbackup"),

        Heading("Background", "theme", "Background style", "glass vibrancy solid seamless window material mica acrylic"),
        Row("Transparency", "theme", "Window", "opacity see-through translucent glass"),
        Row("Grain", "theme", "Window", "noise texture"),
        Row("Sheen", "theme", "Window", "shine gloss highlight"),
        Row("Seamless in Incognito windows", "theme", "Window", "private page colour header"),
        Row("Each space has its own colour", "theme", "Colour", "tint space"),
        Heading("Colour", "theme", "Tint colour", "accent window hue swatch"),
        Row("Sidebar text", "theme", "Colour", "dark light mode appearance text contrast"),
        Row("Corner radius", "theme", "Page", "rounded corners page card roundness"),
        Row("Border gap", "theme", "Page", "inset margin padding page edge"),
        Row("Websites use", "theme", "Page", "dark mode light mode colour scheme websites pages", "Light or dark websites"),
        Row("Reset Theme", "theme", null, "default restore appearance"),

        Row("Reduce animations", "animations", "Motion", "motion animation springs fades accessibility"),
        Row("Speed", "animations", "Motion", "fast slow quick relaxed snappy duration", "Animation speed"),
        Row("Bounce", "animations", "Motion", "spring springy bouncy smooth overshoot playful", "Animation bounce"),
        Heading("While a page loads", "animations", "Loading animation", "loading backdrop white flash blank transparent colour logo glow shimmer fill breathe skeleton"),
        Row("Loading colour", "animations", "While a page loads", "loading background colour"),
        Heading("While a page you’re on loads", "animations", "Loading indicator", "progress bar loading line glow edge spinner indicator"),

        Row("Tabs show", "layout", "Tabs", "vertical horizontal tabs sidebar top tab bar layout main browsing", "Tab position"),
        Row("Incognito windows", "layout", "Tabs", "private vertical horizontal tabs layout incognito", "Tab position in Incognito"),
        Row("Tab area", "layout", "Tabs", "unified sectioned tab area disable pinned tabs hide pinned section favourites pins folders today tabs", "Unified or sectioned tabs"),
        Row("Always show close buttons", "layout", "Tabs", "x tabs close button hover"),
        Row("Hide the top bar", "layout", "Tabs", "title bar window buttons auto hide full"),
        Row("Side", "layout", "Sidebar", "left right side position sidebar", "Sidebar position"),
        Row("Width", "layout", "Sidebar", "size wide narrow", "Sidebar width"),
        Row("Compact rows", "layout", "Sidebar", "dense smaller tabs density tab rows"),
        Row("Show at the edge", "layout", "Sidebar", "peek hover float sidebar auto hide pointer reaches edge", "Show the hidden sidebar at the edge"),
        Row("Folders open", "layout", "Tab strip", "folders horizontal tabs dropdown sideways inline chrome tab groups menu expand", "Horizontal folder style"),
        Row("When tabs fill the bar", "layout", "Tab strip", "overflow scroll shrink narrow compact chrome many horizontal tab strip", "Horizontal tab overflow"),
        Row("Bookmarks bar", "layout", "Tab strip", "bookmarks bar favourites toolbar star saved pages horizontal", "Show the bookmarks bar"),

        Row("New tabs go at the", "tabs", "Opening", "new tabs top bottom order place", "New tab position"),
        Row("Switch to tabs opened with Ctrl-click", "tabs", "Opening", "background foreground links command click focus"),
        Row("Open a New Tab page", "tabs", "Opening", "new tab page empty blank start ctrl t logo"),
        Row("After closing a tab, show", "tabs", "Closing", "close select next previous"),
        Row("Close tabs I haven’t viewed in", "tabs", "Closing", "archive old idle auto close cleanup tidy", "Close idle tabs automatically"),
        Row("Picture in Picture when switching tabs", "tabs", "Video", "pip video floating player"),
        Row("Unload background tabs after", "tabs", "Memory", "memory sleep suspend discard performance ram"),
        Row("Sites never unloaded", "tabs", "Memory", "never sleep keep awake loaded exception site memory discard"),

        Heading("Spaces", "spaces", "Spaces", "workspace rename reorder icon colour delete add new"),
        Heading("Profiles", "spaces", "Profiles", "cookies sign-ins accounts separate logins new"),
        Row("Same bookmarks in every profile", "spaces", "Profiles", "bookmarks shared share all profiles same common one set"),

        Row("Search engine", "search", "Search engine", "google duckduckgo bing kagi ecosia default"),
        Row("Search URL", "search", "Search engine", "custom url template %s", "Custom search engine"),
        Row("Search suggestions", "search", "Suggestions in the command bar", "autocomplete address bar"),
        Row("Pages from your history", "search", "Suggestions in the command bar", "history suggestions autocomplete"),
        Row("Open tabs", "search", "Suggestions in the command bar", "switch to tab", "Suggest open tabs"),
        Row("Bookmarks", "search", "Suggestions in the command bar", "bookmark saved pages star", "Suggest bookmarks"),

        Row("Save files to", "downloads", "Location", "location folder directory save", "Download folder"),
        Row("Ask where to save each file", "downloads", "Location", "prompt location"),
        Row("Show the downloads list when a download starts", "downloads", "During and after", "panel popup"),
        Row("Open safe files after downloading", "downloads", "During and after", "auto open pdf"),
        Row("Downloads list", "downloads", "This session", "clear list", "Clear finished downloads"),

        Row("Save browsing history", "privacy", "History", "history record"),
        Row("Clear history when Tuff quits", "privacy", "History", "delete erase quit"),
        Row("History", "privacy", "History", "clear delete erase view browsing history", "Show or clear history"),
        Row("Cookies and site data", "privacy", "Website data", "clear remove delete sign out logins storage", "Cookies and website data"),
        Row("Cache", "privacy", "Website data", "clear cache storage", "Empty cache"),
        Row("Block ads and trackers", "privacy", "Content blocking", "ad blocker adblock ublock tracking easylist filter lists"),
        Heading("Lists for other languages", "privacy", "Regional filter lists", "regional language country filter lists easylist germany french spanish italian dutch polish russian japanese chinese korean nordic"),
        Heading("My filter rules", "privacy", "My filter rules", "custom user own filters rules adblock ublock block hide exception allow whitelist @@ ## #@#"),
        Row("Upgrade to HTTPS", "privacy", "Security", "secure ssl tls https-first"),
        Row("Always use secure connections", "privacy", "Security", "https-only https-first secure ssl tls insecure http warning"),
        Row("Warn about fraudulent websites", "privacy", "Security", "phishing malware safe browsing fraud smartscreen"),
        Row("When a language isn’t on this PC", "privacy", "Translation", "translate page language download google translate offline foreign"),
        Row("Ask sites not to sell or share my data", "privacy", "Tracking", "global privacy control gpc sec-gpc do not track dnt sell share opt out ccpa"),
        Row("Share anonymous usage statistics", "privacy", "Analytics", "analytics telemetry tracking posthog usage data statistics"),

        Heading("What to sync", "sync", "What to sync", "sync bookmarks history passwords open tabs devices spaces sidebar pinned favorites essentials workspaces zen"),

        Row("Save and fill passwords", "passwords", null, "passwords logins autofill sign in save offer"),
        Row("Export passwords", "passwords", null, "csv export passwords backup"),
        Row("Autofill contact details", "autofill", null, "contacts name email phone address autofill"),
        Heading("Addresses", "autofill", "Saved addresses", "addresses shipping billing home work add edit delete autofill forms"),
        Heading("Cards", "autofill", "Payment cards", "credit debit cards card payment checkout autofill visa mastercard amex add edit delete"),

        Row("Remember my choice by default", "websites", "Site permissions", "permissions remember camera microphone"),
        Row("Block location requests", "websites", "Site permissions", "location geolocation gps deny automatically"),
        Heading("Speech to text", "websites", "Speech to text", "microphone dictation voice typing speech recognition input whisper"),
        Heading("Sites", "websites", "Settings for each site", "site permissions camera microphone location notifications ask allow deny block reset per site"),
        Row("Block pop-ups", "websites", "Content", "popup popups windows new tabs"),
        Row("Block cross-site cookies", "websites", "Content", "third party tracking cookies"),
        Row("Allow JavaScript", "websites", "Content", "js scripts disable"),
        Row("Autoplay video and audio", "websites", "Content", "media sound video mute"),
        Heading("Web apps", "websites", "Web apps", "install site as app uninstall start menu"),
        Row("Default zoom", "websites", "Zoom & text", "page zoom size scale bigger smaller"),
        Row("Never use font sizes smaller than", "websites", "Zoom & text", "text font size small readability", "Minimum font size"),

        Heading("Add extensions", "extensions", "Add extensions", "install chrome web store firefox add-ons load unpacked crx xpi"),
        Heading("Installed", "extensions", "Installed extensions", "remove disable options update"),

        Row("DuckDuckGo Bangs", "mods", null, "bangs ! !yt !w search shortcuts"),
        Row("Look up a bang", "mods/bangs", "DuckDuckGo Bangs", "bangs search"),
        Row("Bang list", "mods/bangs", "DuckDuckGo Bangs", "bangs download", "Update bang list"),
        Row("Your bangs", "mods/bangs", "DuckDuckGo Bangs", "custom bangs add keyword"),
        Row("Strip Tracking Parameters", "mods", null, "utm fbclid gclid clean link tracking"),
        Row("Media Player", "mods", null, "now playing music song artist album cover sidebar card spotify youtube visualizer glass"),
        Row("Hide Cookie Banners", "mods", null, "cookies consent annoyances ubo hide banners"),
        Row("Per-Site Mods", "mods", null, "custom css javascript js zap element userstyle userscript"),
        Row("Site mods", "mods/sites", "Per-Site Mods", "custom css javascript zapped hidden elements"),
        Row("Link Routing", "mods", null, "links apps space air traffic control rules"),
        Row("From app", "mods/links", "Link Routing", "route rule slack mail"),

        new("shortcuts", "Keyboard shortcuts", null, null, "keys hotkeys keyboard change customize remap record restore defaults key bindings menu commands"),
        Row("Swipe between pages", "shortcuts", "Gestures", "back forward touchscreen touchpad two finger swipe navigation"),

        Row("Developer tools", "advanced", "Developer", "web inspector devtools inspect element console"),
        Row("Identify as", "advanced", "User agent", "safari chrome firefox browser identify custom", "User agent"),
        Row("Show where links go", "advanced", "Pages", "status bar link address preview hover"),
        Row("Back up or move your settings", "advanced", "Backup & reset", "backup export import json file move", "Export or import settings"),
        Row("Reset all settings", "advanced", "Backup & reset", "defaults factory restore"),
        Row("Log", "advanced", "Files", "error problem file data folder"),

        Row("Software update", "about", null, "version update about upgrade new release", "Check for updates"),
        Row("Channel", "about", null, "nightly stable releases builds", "Update channel"),
        Row("Check automatically", "about", null, "update daily background", "Check for updates automatically"),
        Heading("Crash reports", "about", "Crash reports", "crash report quit unexpectedly bug issue github log"),
    ];

    /// <summary>In lower case, with one spelling of words written two ways, so "color" finds "colour".</summary>
    public static string Normalize(string text) => text.ToLowerInvariant().Replace('’', '\'').Replace("colour", "color").Replace("favourite", "favorite");

    private static string[] Words(string query) => Normalize(query).Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);

    /// <summary>Settings with every word of the query, best first: titles that start with it, then titles with each word, then the rest.</summary>
    public static List<SettingsEntry> Find(string query)
    {
        var (words, whole) = (Words(query), Normalize(query.Trim()));
        if (words.Length == 0) return [];
        return [.. Entries.Select(entry => (Entry: entry, Title: Normalize(entry.Title)))
            .Where(e => $"{e.Title} {Normalize(e.Entry.Group ?? "")} {Normalize(e.Entry.Terms)}" is var all && words.All(all.Contains))
            .OrderBy(e => e.Title.StartsWith(whole, StringComparison.Ordinal) ? 0 : words.All(e.Title.Contains) ? 1 : 2).Select(e => e.Entry)];
    }

    /// <summary>Pages whose name, or another name for them, has every word of the query.</summary>
    public static List<SettingsPageInfo> FindPages(string query) =>
        Words(query) is { Length: > 0 } words ? [.. Pages.Where(p => Normalize($"{p.Title} {p.Keywords}") is var all && words.All(all.Contains))] : [];

    /// <summary>Where Enter goes: a page the query names, else the best setting, else a page found by another name.</summary>
    public static (string Page, string? Anchor)? Best(string query)
    {
        var pages = FindPages(query);
        if (pages.FirstOrDefault(p => Normalize(p.Title).Contains(Normalize(query.Trim()))) is { } named) return (named.Id, null);
        if (Find(query).FirstOrDefault() is { } entry) return (entry.Page, entry.Anchor);
        return pages.Count > 0 ? (pages[0].Id, null) : null;
    }
}
