//! All text and paths here are application constants. User data, including
//! extension names and profile names, is rendered with DOM text nodes.
use std::fmt::Write;

pub(super) const LOGO: &str = include_str!("logo.svg");

// Page ID, display name, alternate search terms, section, line icon.
const PAGES: &[(&str, &str, &str, &str, &str)] = &[
    (
        "general",
        "General",
        "startup quit default browser",
        "",
        "M9 4l1-2h4l1 2 2 1 2-.5 2 3.5-1.5 2v4l1.5 2-2 3.5-2-.5-2 1-1 2h-4l-1-2-2-1-2 .5L3 16l1.5-2v-4L3 8l2-3.5L7 5z M15.5 12a3.5 3.5 0 1 1-7 0 3.5 3.5 0 0 1 7 0",
    ),
    (
        "sync",
        "Sync",
        "cloud mozilla firefox zen account sign in devices",
        "",
        "M3 10a9 9 0 0 1 15-5l3 3m0-5v5h-5M21 14a9 9 0 0 1-15 5l-3-3m0 5v-5h5",
    ),
    (
        "import",
        "Import",
        "migrate switch from another browser",
        "",
        "M12 3v12m-5-5 5 5 5-5M3 14v5q0 2 2 2h14q2 0 2-2v-5",
    ),
    (
        "backup",
        "Backup & Restore",
        "export import save everything file restore",
        "",
        "M2 14l3-9q.4-1 2-1h10q1.6 0 2 1l3 9M5 13h14q3 0 3 3v1q0 3-3 3H5q-3 0-3-3v-1q0-3 3-3M6 16.5h.2m3 0h.2",
    ),
    (
        "theme",
        "Theme",
        "appearance look colour",
        "Appearance",
        "M12 2a10 10 0 1 0 0 20c5 0-1-6 4-6h2c7 0 5-14-6-14M7 9h.2m3-3h.2m4 1h.2m3 3h.2M6 13h.2",
    ),
    (
        "layout",
        "Layout",
        "sidebar tab position",
        "",
        "M5 4h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V6q0-2 2-2M9 4v16M6 8h.2m0 3H6",
    ),
    (
        "animations",
        "Animations",
        "motion loading",
        "",
        "M10 5q1 8 8 9-7 1-8 8-1-7-8-8 7-1 8-9M18 2v7m-3.5-3.5h7",
    ),
    (
        "tabs",
        "Tabs",
        "",
        "Browsing",
        "M11 3h8q2 0 2 2v8q0 2-2 2H9V5q0-2 2-2M6 9H5q-2 0-2 2v8q0 2 2 2h8q2 0 2-2v-1",
    ),
    (
        "spaces",
        "Spaces & Profiles",
        "workspaces",
        "",
        "M2 7l10-5 10 5-10 5zM2 12l10 5 10-5M2 17l10 5 10-5",
    ),
    (
        "search",
        "Search",
        "search engine",
        "",
        "M17 10a7 7 0 1 1-14 0 7 7 0 0 1 14 0m-2 5 6 6",
    ),
    (
        "downloads",
        "Downloads",
        "files",
        "",
        "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M12 7v10m-4-4 4 4 4-4",
    ),
    (
        "privacy",
        "Privacy & Security",
        "security",
        "Privacy",
        "M12 2l8 3v6q0 7-8 11-8-4-8-11V5zM8.5 11.5l2.5 2.5 5-5",
    ),
    (
        "passwords",
        "Passwords",
        "logins sign in autofill",
        "",
        "M11 9a6 6 0 1 1 4 4l-3 3H9v3H6v2H3v-4zM17 7h.2",
    ),
    (
        "autofill",
        "Addresses & Cards",
        "autofill contact payment",
        "",
        "M5 5h14q3 0 3 3v8q0 3-3 3H5q-3 0-3-3V8q0-3 3-3M2 10h20M6 15h4",
    ),
    (
        "websites",
        "Websites",
        "sites permissions content",
        "",
        "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M2 12h20M12 2q-9 10 0 20 9-10 0-20",
    ),
    (
        "extensions",
        "Extensions",
        "add-ons plugins",
        "Add-ons",
        "M3 6h6a3 3 0 1 1 6 0h4v5a3 3 0 1 1 0 6v4h-6a3 3 0 1 0-6 0H3v-5a3 3 0 1 0 0-6z",
    ),
    (
        "mods",
        "Mods",
        "extras tweaks",
        "",
        "M14 4a6 6 0 0 0-3 7l-8 8 2 2 8-8a6 6 0 0 0 7-7l-4 4-3-3 4-4z",
    ),
    (
        "shortcuts",
        "Shortcuts & Gestures",
        "keyboard keys hotkeys",
        " ",
        "M4 5h16q2 0 2 2v10q0 2-2 2H4q-2 0-2-2V7q0-2 2-2M6 9h.1m4 0h.1m4 0h.1m4 0h.1M6 12h.1m4 0h.1m4 0h.1m4 0h.1M8 15h8",
    ),
    (
        "advanced",
        "Advanced",
        "developer",
        "",
        "M3 6h3m4 0h11M3 12h11m4 0h3M3 18h6m4 0h8M10 6a2 2 0 1 1-4 0 2 2 0 0 1 4 0M18 12a2 2 0 1 1-4 0 2 2 0 0 1 4 0M13 18a2 2 0 1 1-4 0 2 2 0 0 1 4 0",
    ),
    (
        "about",
        "About Tuff",
        "version",
        "",
        "M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M12 7.5v.2M11 11h1v6m-1 0h2",
    ),
];

#[derive(Default)]
struct Page(String);
impl Page {
    fn sub(&mut self, text: &str) {
        write!(self.0, "<p class='sub'>{text}</p>").unwrap()
    }
    fn group(&mut self, title: &str) {
        write!(
            self.0,
            "</div><h2 data-anchor='group:{title}'>{title}</h2><div class='card'>"
        )
        .unwrap()
    }
    fn row(&mut self, title: &str, help: &str, control: &str) {
        write!(self.0,"<div class='row' data-anchor='{title}'><div class='words'><b>{title}</b><small>{help}</small></div><div class='controls'>{control}</div></div>").unwrap()
    }
    fn check(&mut self, path: &str, title: &str, help: &str) {
        self.row(
            title,
            help,
            &format!(
                "<input type='checkbox' role='switch' data-path='{path}' aria-label='{title}'>"
            ),
        )
    }
    fn select(&mut self, path: &str, title: &str, help: &str, choices: &str) {
        let mut control = format!("<select data-path='{path}' aria-label='{title}'>");
        for option in choices.split('|') {
            let (value, label) = option.split_once(':').unwrap_or((option, option));
            write!(control, "<option value='{value}'>{label}</option>").unwrap();
        }
        control.push_str("</select>");
        self.row(title, help, &control)
    }
    fn segment(&mut self, path: &str, title: &str, choices: &str) {
        let buttons = choices
            .split_whitespace()
            .map(|label| {
                format!(
                    "<button data-value='{}'>{label}</button>",
                    label.to_lowercase()
                )
            })
            .collect::<String>();
        self.row(title,"",&format!("<div role='group' class='segments' data-path='{path}' aria-label='{title}'>{buttons}</div>"))
    }
    fn tiles(&mut self, path: &str, title: &str, choices: &str) {
        self.group(title);
        write!(
            self.0,
            "<div role='group' class='tiles' data-path='{path}' aria-label='{title}'>"
        )
        .unwrap();
        for option in choices.split('|') {
            let (key, name) = option.split_once(':').unwrap();
            let logo = if key.starts_with("logo") { LOGO } else { "" };
            write!(self.0,"<button data-value='{key}'><span class='preview {key}'><i>{logo}</i></span>{name}</button>").unwrap();
        }
        self.0.push_str("</div>");
    }
    fn range(&mut self, path: &str, title: &str, min: u16, max: u16, step: u16) {
        self.row(title,"",&format!("<input type='range' min='{min}' max='{max}' step='{step}' data-path='{path}' aria-label='{title}'><output></output>"))
    }
    fn slot(&mut self, id: &str) {
        write!(
            self.0,
            "</div><div id='{id}' class='slot'></div><div class='card'>"
        )
        .unwrap()
    }
    fn link(&mut self, title: &str, help: &str, id: &str, label: &str) {
        self.row(
            title,
            help,
            &format!("<button data-go='{id}'>{label} ›</button>"),
        )
    }
}

pub(super) fn render() -> (String, String) {
    let (mut sidebar, mut content) = (String::new(), String::new());
    for &(id, title, terms, section, icon) in PAGES {
        if !section.is_empty() {
            write!(sidebar, "<h3>{section}</h3>").unwrap();
        }
        write!(sidebar,"<button data-go='{id}' data-terms='{terms}'><svg viewBox='0 0 24 24' aria-hidden='true'><path d='{icon}'/></svg><span>{title}</span></button>").unwrap();
        let mut p = Page::default();
        write!(
            p.0,
            "<article id='page-{id}' hidden><h1>{title}</h1><div class='card'>"
        )
        .unwrap();
        build(&mut p, id);
        p.0.push_str("</div></article>");
        content.push_str(&p.0);
    }
    (sidebar, content)
}

fn build(p: &mut Page, id: &str) {
    match id {
        "general" => {
            p.sub("How Tuff starts, quits and moves.");
            p.group("Default browser");
            p.row(
                "Default browser",
                "Choose which browser opens links from other apps.",
                "<button data-call='defaultBrowser'>Make Default…</button>",
            );
            p.group("Startup & quitting");
            p.check("general.restoreSession","Reopen tabs","Pick up where you left off when Tuff opens. Spaces, pinned tabs and favourites are always kept.");
            p.check("behavior.confirmQuit", "Ask before quitting", "");
            p.group("Menus");
            p.check(
                "behavior.nativeContextMenu",
                "Native right-click menu",
                "Use the browser engine’s own menu when you right-click a page.",
            );
        }
        "theme" => {
            p.sub("The window’s background and colour.");
            p.tiles(
                "theme.style",
                "Background",
                "glass:Glass|vibrancy:Vibrancy|solid:Solid|seamless:Seamless",
            );
            p.0.push_str("<small id='style-info'></small>");
            p.group("Window");
            p.range("theme.tintOpacity", "Transparency", 0, 80, 2);
            p.range("theme.grain", "Grain", 0, 100, 2);
            p.range("theme.sheen", "Sheen", 0, 100, 2);
            p.check(
                "theme.incognitoSeamless",
                "Seamless in Incognito windows",
                "Use the colour of the page header in private windows.",
            );
            p.group("Colour");
            p.check("theme.useSpaceColors", "Each space has its own colour", "");
            p.row(
                "Tint",
                "",
                "<input type='color' data-path='theme.tintHex' aria-label='Tint'>",
            );
            p.select(
                "theme.appearance",
                "Sidebar text",
                "Match Tint chooses light or dark text for contrast.",
                "auto:Match Tint|dark:Light|light:Dark",
            );
            p.group("Page");
            p.range("theme.cardRadius", "Corner radius", 0, 24, 1);
            p.range("theme.cardInset", "Border gap", 0, 20, 1);
            p.select(
                "theme.pageAppearance",
                "Websites use",
                "",
                "auto:Same as Windows|light:Light|dark:Dark",
            );
            p.row(
                "Reset Theme",
                "Keep the loading animation and indicator.",
                "<button id='reset-theme'>Reset Theme</button>",
            );
        }
        "layout" => {
            p.sub("Where your tabs go.");
            p.group("Tabs");
            p.segment("tabs.layout", "Tabs show", "Vertical Horizontal");
            p.segment(
                "tabs.incognitoLayout",
                "Incognito windows",
                "Vertical Horizontal",
            );
            p.select("tabs.unifiedTabArea","Tab area","Sectioned keeps pinned tabs above the rest. Unified mixes folders and tabs in one list.","false:Sectioned|true:Unified");
            p.check(
                "tabs.alwaysShowCloseButton",
                "Always show close buttons",
                "Otherwise they appear on hover.",
            );
            p.check(
                "behavior.hideTopBar",
                "Hide the top bar",
                "Move to the top of the window to bring it back.",
            );
            p.group("Sidebar");
            p.segment("tabs.sidebarSide", "Side", "Left Right");
            p.range("general.sidebarWidth", "Width", 200, 420, 4);
            p.check("tabs.compactRows", "Compact rows", "Fit more tabs.");
            p.check(
                "behavior.peekSidebarOnEdge",
                "Show at the edge",
                "Point at the edge of the window to reveal a hidden sidebar.",
            );
            p.group("Tab strip");
            p.select(
                "tabs.horizontalFolderStyle",
                "Folders open",
                "",
                "dropdown:As a menu|sideways:Sideways",
            );
            p.select(
                "tabs.horizontalTabOverflow",
                "When tabs fill the bar",
                "Shrink keeps every tab in view.",
                "scroll:Scroll|shrink:Shrink",
            );
            p.check(
                "tabs.showBookmarksBar",
                "Bookmarks bar",
                "Show bookmarks under the address bar.",
            );
        }
        "animations" => {
            p.sub("What moves while you browse.");
            p.group("Motion");
            p.check(
                "general.reduceMotion",
                "Reduce animations",
                "Switch tabs and spaces without springs and fades.",
            );
            p.select(
                "general.animationSpeed",
                "Speed",
                "How quickly panels, tabs and cards move.",
                "relaxed:Relaxed|normal:Normal|snappy:Snappy",
            );
            p.select(
                "general.animationBounce",
                "Bounce",
                "How much things spring past where they land.",
                "smooth:Smooth|normal:Normal|bouncy:Bouncy",
            );
            p.tiles("theme.loadingBackdrop","While a page loads","blank:Blank|clear:Transparent|color:Colour|logoGlow:Glow|logoShimmer:Shimmer|logoFill:Fill|logoBreathe:Breathe");
            p.row("Loading colour","For the Colour choice.","<input type='color' data-path='theme.loadingColorHex' aria-label='Loading colour'>");
            p.tiles(
                "theme.loadingIndicator",
                "While a page you’re on loads",
                "spinner:Tab spinner|bar:Progress bar|edge:Glowing edge",
            );
        }
        "tabs" => {
            p.sub("Opening, closing and tidying up.");
            p.link(
                "Tab position",
                "Choose vertical or horizontal tabs.",
                "layout",
                "Layout",
            );
            p.group("Opening");
            p.select(
                "tabs.newTabPosition",
                "New tabs go at the",
                "Links opened from a page go right after it.",
                "top:Top|bottom:Bottom",
            );
            p.check(
                "tabs.foregroundLinks",
                "Switch to tabs opened with Ctrl-click",
                "Hold Shift while clicking to do the opposite.",
            );
            p.check(
                "tabs.newTabPageHorizontal",
                "Open a New Tab page",
                "For horizontal tabs.",
            );
            p.check(
                "tabs.newTabPageVertical",
                "Open a New Tab page",
                "For vertical tabs.",
            );
            p.group("Closing");
            p.select(
                "tabs.afterClose",
                "After closing a tab, show",
                "",
                "below:Tab below|above:Tab above|recent:Last used tab",
            );
            p.select(
                "tabs.closeIdleAfterHours",
                "Close tabs I haven’t viewed in",
                "Pinned tabs and favourites stay open.",
                "12:12 hours|24:1 day|168:1 week|720:30 days|0:Never",
            );
            p.row(
                "Archived tabs",
                "",
                "<button data-cmd='history'>Show History</button>",
            );
            p.group("Video");
            p.check(
                "tabs.autoPictureInPicture",
                "Picture in Picture when switching tabs",
                "Keep a video with sound playing in a floating window until you return.",
            );
            p.group("Memory");
            p.select(
                "general.sleepAfterMinutes",
                "Unload background tabs after",
                "Select an unloaded tab to reload it.",
                "10:10 minutes|30:30 minutes|60:1 hour|180:3 hours|0:Never",
            );
            p.link(
                "Sites never unloaded",
                "Set Unloading to Never for individual sites.",
                "websites",
                "Websites",
            );
        }
        "search" => {
            p.sub("What happens when you type something that isn’t an address.");
            p.group("Search engine");
            p.select("general.searchEngine","Search engine","","google:Google|duckduckgo:DuckDuckGo|bing:Bing|brave:Brave Search|ecosia:Ecosia|kagi:Kagi|startpage:Startpage|perplexity:Perplexity|custom:Custom…");
            p.row("Search URL","Use %s where the search terms go.","<input data-path='search.customTemplate' aria-label='Search URL' placeholder='https://example.com/?q=%s'>");
            p.group("Suggestions in the command bar");
            p.check("general.searchSuggestions", "Search suggestions", "");
            p.check("search.historySuggestions", "Pages from your history", "");
            p.check(
                "search.openTabSuggestions",
                "Open tabs",
                "Switch to a tab that’s already open.",
            );
            p.check("search.bookmarkSuggestions", "Bookmarks", "");
            p.group("Bangs");
            p.link(
                "DuckDuckGo Bangs",
                "Search a site directly with !yt, !w or !gh.",
                "mods/bangs",
                "Manage",
            );
        }
        "downloads" => {
            p.sub("Where files go and what happens next.");
            p.group("Location");
            p.row("Save files to","Leave empty for your Downloads folder.","<input data-path='downloads.folderPath' aria-label='Download folder' placeholder='Downloads'><button data-optional='downloads.choose' id='choose-folder'>Change…</button>");
            p.check(
                "downloads.askWhereToSave",
                "Ask where to save each file",
                "",
            );
            p.group("During and after");
            p.check(
                "downloads.showPanelOnStart",
                "Show the downloads list when a download starts",
                "",
            );
            p.check(
                "downloads.openSafeFiles",
                "Open safe files after downloading",
                "PDFs, pictures, audio, video and text files.",
            );
            p.group("This session");
            p.row("Downloads list","","<button data-cmd='downloads'>Show</button><button data-optional='downloads.clear' data-call='downloads.clear'>Clear Finished</button>");
        }
        "privacy" => privacy(p),
        "websites" => websites(p),
        "passwords" => {
            p.check(
                "privacy.passwords",
                "Fill saved passwords",
                "Choose Fill Saved Details from the page menu. Saved passwords are shared by all profiles.",
            );
            p.slot("passwords");
        }
        "autofill" => {
            p.check(
                "privacy.contactAutofill",
                "Autofill contact details",
                "Choose Fill Saved Details from the page menu to fill an address.",
            );
            p.slot("autofill");
        }
        "extensions" => {
            p.sub("Add extensions and choose what they can access.");
            p.slot("extensions");
            p.check(
                "general.autoUpdateExtensions",
                "Update extensions by themselves",
                "An update that needs more access waits for your approval.",
            );
        }
        "mods" => {
            p.sub("Small extras that change how Tuff works.");
            p.group("Browsing");
            p.check(
                "mods.bangs",
                "DuckDuckGo Bangs",
                "Type !yt, !w or !gh before a search to go directly to that site.",
            );
            p.slot("bangs");
            p.check(
                "mods.stripTrackingParams",
                "Strip Tracking Parameters",
                "Remove tracking parameters such as utm_source and fbclid from links.",
            );
            p.check(
                "mods.hideCookieBanners",
                "Hide Cookie Banners",
                "Requires the ad blocker in Privacy & Security.",
            );
            p.slot("site-mods");
            p.slot("links");
            p.group("Media Player");
            p.check(
                "mods.mediaPlayer",
                "Media Player",
                "Show what’s playing in the sidebar.",
            );
            p.check("mods.mediaPlayerOnItsTab", "Show music on its own tab", "");
        }
        "shortcuts" => {
            p.sub("Click a shortcut and press the new keys. Backspace clears it. Esc cancels.");
            p.group("Gestures");
            p.check(
                "advanced.swipeNavigation",
                "Swipe between pages",
                "Swipe on a touchscreen to go back and forward.",
            );
            p.link(
                "Show the hidden sidebar",
                "Move the pointer to the edge of the window.",
                "layout",
                "Layout",
            );
            p.slot("shortcuts");
        }
        "advanced" => {
            p.group("Developer");
            p.check(
                "advanced.webInspector",
                "Developer tools",
                "Open from the page menu or right-click and choose Inspect Element.",
            );
            p.group("User agent");
            p.select("advanced.userAgent","Identify as","Tuff’s own matches its browser engine.","safari:Tuff’s own|chrome:Chrome|firefox:Firefox|macSafari:Safari on a Mac|custom:Custom");
            p.row("Custom string","","<input data-path='advanced.customUserAgent' aria-label='Custom string' placeholder='Mozilla/5.0 …'>");
            p.group("Pages");
            p.check(
                "advanced.linkPreviews",
                "Show where links go",
                "Show the address at the bottom of the page when you point at a link.",
            );
            p.group("Backup & reset");
            p.row("Back up or move your settings","","<button id='import-settings'>Import…</button><button id='export-settings'>Export…</button>");
            p.link(
                "Back up everything",
                "Save your tabs, spaces, bookmarks, passwords and more.",
                "backup",
                "Backup & Restore",
            );
            p.row(
                "Reset all settings",
                "Keep your spaces, tabs and extensions.",
                "<button class='danger' id='reset'>Reset…</button>",
            );
            p.group("Files");
            p.row(
                "Tuff’s data",
                "",
                "<button data-call='settings.folder'>Show</button>",
            );
            p.row(
                "Log",
                "Recent errors and warnings.",
                "<button data-call='settings.log'>Show</button>",
            );
        }
        "about" => {
            p.0.push_str(&format!(
                "<div class='brand'>{LOGO}<strong>Tuff for Windows</strong></div>"
            ));
            p.slot("about");
        }
        _ => p.slot(id),
    }
}

fn privacy(p: &mut Page) {
    p.sub("What Tuff remembers, and what it blocks.");
    p.group("History");
    p.check(
        "privacy.saveHistory",
        "Save browsing history",
        "Used for suggestions in the command bar.",
    );
    p.check(
        "privacy.clearHistoryOnQuit",
        "Clear history when Tuff quits",
        "Also clear closed and archived tabs and the downloads list.",
    );
    p.row("History","","<button data-cmd='history'>Show History</button><button class='danger' data-cmd='clearHistory'>Clear History…</button>");
    p.slot("website-data");
    p.group("Content blocking");
    p.check(
        "privacy.blockAds",
        "Block ads and trackers",
        "Block requests before they load and hide empty ad spaces.",
    );
    p.slot("blocking");
    p.slot("filters");
    p.group("Security");
    p.check(
        "privacy.upgradeToHTTPS",
        "Upgrade to HTTPS",
        "Try a secure connection first.",
    );
    p.check(
        "privacy.httpsOnly",
        "Always use secure connections",
        "Warn before opening a site without HTTPS.",
    );
    p.check(
        "privacy.fraudWarnings",
        "Warn about fraudulent websites",
        "Use Microsoft Defender SmartScreen for new tabs.",
    );
    p.group("Translation");
    p.select(
        "privacy.translationFallback",
        "When a language isn’t on this PC",
        "Google Translate sends the page’s text to Google.",
        "ask:Ask|download:Download it|google:Use Google Translate",
    );
    p.group("Analytics");
    p.check(
        "privacy.shareUsageStats",
        "Share anonymous usage statistics",
        "Share launch counts, Tuff version and common settings with Tuff through PostHog. Excludes addresses, searches and browsing history. Turning this off clears the random installation ID.",
    );
    p.group("Tracking");
    p.check(
        "privacy.globalPrivacyControl",
        "Ask sites not to sell or share my data",
        "Send Global Privacy Control with each request.",
    );
    p.link(
        "Permissions, pop-ups, JavaScript and zoom",
        "Manage site permissions and content.",
        "websites",
        "Websites",
    );
}

fn websites(p: &mut Page) {
    p.sub("What sites may do, and how their pages are shown.");
    p.group("Site permissions");
    p.check(
        "privacy.rememberMediaPermissions",
        "Remember my choice by default",
        "Start with Remember for this site turned on when a site asks.",
    );
    p.check(
        "privacy.blockLocationRequests",
        "Block location requests",
        "Sites you’ve explicitly allowed can still ask for your location.",
    );
    p.slot("sites");
    p.group("Content");
    p.check(
        "privacy.blockPopups",
        "Block pop-ups",
        "Pages can open new tabs only when you click.",
    );
    p.check(
        "privacy.blockCrossSiteCookies",
        "Block cross-site cookies",
        "Stop trackers from following you between sites.",
    );
    p.check(
        "privacy.javaScript",
        "Allow JavaScript",
        "Most sites need it. Applies on the next page load.",
    );
    p.select(
        "privacy.autoplay",
        "Autoplay video and audio",
        "",
        "allow:Allow|muted:Muted only|never:Never",
    );
    p.slot("web-apps");
    p.group("Zoom & text");
    p.select("advanced.defaultZoom","Default zoom","","0.5:50%|0.67:67%|0.75:75%|0.8:80%|0.9:90%|1:100%|1.1:110%|1.25:125%|1.5:150%|1.75:175%|2:200%");
    p.select("advanced.minimumFontSize","Never use font sizes smaller than","","0:No minimum|9:9 px|10:10 px|11:11 px|12:12 px|14:14 px|16:16 px|18:18 px|20:20 px|24:24 px");
}
