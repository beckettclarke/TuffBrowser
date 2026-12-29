//! The chrome runs in its own local WebView2. Only its measured page slots become
//! native child views. Keep transient UI (notably the focused field) out of refreshes.
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fmt::Write;
use url::Url;

pub fn html() -> String {
    include_str!("chrome/window.html")
        .replace("@style", include_str!("chrome/window.css"))
        .replace("@icons", include_str!("chrome/icons.svg"))
        .replace("@logo", include_str!("../../branding/TuffBrowser Logo.svg"))
        .replace("@script", include_str!("chrome/window.js"))
}

fn list(v: &Value) -> &[Value] {
    v.as_array().map_or(&[], Vec::as_slice)
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

fn color(s: &str) -> Option<u32> {
    let rgb = s.trim_start_matches('#');
    (rgb.len() == 6 && rgb.bytes().all(|c| c.is_ascii_hexdigit()))
        .then(|| u32::from_str_radix(rgb, 16).ok())
        .flatten()
}

fn icon(symbol: &str) -> String {
    format!(
        r##"<svg aria-hidden="true"><use href="#i-{}"/></svg>"##,
        esc(symbol)
    )
}

fn folder_icon(folder: &Value, expanded: bool) -> String {
    let tone = match text(&folder["color"]) {
        "blue" => "#408ffa",
        "red" => "#f05757",
        "yellow" => "#f2c238",
        "green" => "#3dc270",
        "pink" => "#f070ad",
        "purple" => "#ad70f5",
        "cyan" => "#33bddb",
        "orange" => "#f58f38",
        _ => "currentColor",
    };
    let base = if expanded {
        "folder.fill.open"
    } else {
        "folder.fill"
    };
    let mark = text(&folder["icon"]);
    let emblem = if mark.is_empty() {
        String::new()
    } else {
        icon(mark)
    };
    format!(
        r#"<i class=folder-icon style="color:{tone}">{}{emblem}</i>"#,
        icon(base)
    )
}

fn host(address: &str) -> String {
    if matches!(address, "" | "about:blank") {
        return String::new();
    }
    match Url::parse(address) {
        Ok(u) if u.scheme() == "file" => u.path().rsplit('/').next().unwrap_or("File").to_owned(),
        Ok(u) if u.scheme() == "tuff" => format!("Tuff · {}", u.host_str().unwrap_or_default()),
        Ok(u) => {
            let domain = u.host_str().unwrap_or(u.scheme());
            let mut label = domain.strip_prefix("www.").unwrap_or(domain).to_owned();
            if let Some(port) = u.port() {
                let _ = write!(label, ":{port}");
            }
            label
        }
        _ => address.to_owned(),
    }
}

fn title(tab: &Value) -> String {
    for key in ["customTitle", "title"] {
        if let Some(t) = tab[key].as_str().filter(|s| !s.trim().is_empty()) {
            return t.to_owned();
        }
    }
    let domain = host(text(&tab["url"]));
    if domain.is_empty() {
        "New Tab".to_owned()
    } else {
        domain
    }
}

// Favicons may be remote URLs. Never fetch a remote resource from the trusted
// view, which would also associate sites across profiles. Show a monogram until
// the host has a local image.
fn site_icon(tab: &Value) -> String {
    if tab["loading"] == true {
        return "<i class=spinner></i>".into();
    }
    let src = text(&tab["favicon"]);
    if src.starts_with("data:image/") && src.len() <= 131072 && src.contains(";base64,") {
        return format!(r#"<img alt="" draggable="false" src="{}">"#, esc(src));
    }
    let domain = host(text(&tab["url"]));
    if domain.is_empty() {
        return icon("globe");
    }
    if domain.starts_with("Tuff · ") {
        return "<span class=logo></span>".into();
    }
    let hue = domain
        .bytes()
        .fold(0_u32, |h, c| (h * 31 + u32::from(c)) % 360);
    let initial = domain.chars().next().unwrap_or('?').to_ascii_uppercase();
    format!(
        "<b class=monogram style=\"--h:{hue}\">{}</b>",
        esc(&initial.to_string())
    )
}

struct Window<'a> {
    state: &'a Value,
    active: &'a Value,
    space: &'a Value,
    prefs: &'a Value,
    horizontal: bool,
    private: bool,
    split: &'a [Value],
    commands: HashMap<&'a str, &'a Value>,
}

impl<'a> Window<'a> {
    fn new(state: &'a Value) -> Self {
        let private = state["private"] == true;
        let prefs = &state["settings"]["tabs"];
        let horizontal = prefs[if private { "incognitoLayout" } else { "layout" }] == "horizontal";
        let active = list(&state["tabs"])
            .iter()
            .find(|t| t["id"] == state["selected"])
            .unwrap_or(&Value::Null);
        let space = &state["spaces"][state["currentSpace"].as_u64().unwrap_or_default() as usize];
        let commands = list(&state["commands"])
            .iter()
            .map(|c| (text(&c["id"]), c))
            .collect();
        Self {
            state,
            active,
            space,
            prefs,
            horizontal,
            private,
            split: list(&state["split"]),
            commands,
        }
    }

    fn help(&self, id: &str, title: &str) -> String {
        let keys = self
            .commands
            .get(id)
            .map(|c| text(&c["keys"]))
            .unwrap_or_default();
        if keys.is_empty() {
            esc(title)
        } else {
            format!("{} ({})", esc(title), esc(keys))
        }
    }

    fn button(&self, id: &str, symbol: &str, title: &str) -> String {
        let disabled = match id {
            "back" => self.state["canGoBack"] != true,
            "forward" => self.state["canGoForward"] != true,
            "reload" => self.active.is_null(),
            _ => false,
        };
        let help = self.help(id, title);
        format!(
            r#"<button data-cmd="{id}" title="{help}" aria-label="{help}" {}>{}</button>"#,
            if disabled { "disabled" } else { "" },
            icon(symbol)
        )
    }

    fn address(&self) -> String {
        let url = text(&self.active["url"]);
        let domain = host(url);
        let mut bar = String::from("<div class=address>");
        let label = if domain.is_empty() {
            "<span class=muted>Search or enter address…</span>".to_string()
        } else {
            esc(&domain)
        };
        let help = if domain.is_empty() {
            self.help("openLocation", "Open Location")
        } else {
            esc(url)
        };
        if url.starts_with("http://")
            && Url::parse(url).is_ok_and(|url| match url.host() {
                Some(url::Host::Domain("localhost")) => false,
                Some(url::Host::Ipv4(ip)) => !ip.is_loopback(),
                Some(url::Host::Ipv6(ip)) => !ip.is_loopback(),
                _ => true,
            })
        {
            let _ = write!(
                bar,
                "<span class=warning title=\"Not secure\">{}</span>",
                icon("lock.open")
            );
        }
        let _ = write!(
            bar,
            r#"<button data-cmd="openLocation" title="{help}"><span>{label}</span></button>"#
        );
        if !domain.is_empty() {
            bar += &self.button("copyLink", "link", "Copy Link");
        }
        for ext in list(&self.state["extensions"])
            .iter()
            .filter(|e| e["pinned"] == true)
            .take(if self.horizontal { 5 } else { 1 })
        {
            let _ = write!(
                bar,
                r#"<button data-cmd="extension" data-id="{}" title="{}">{}</button>"#,
                esc(text(&ext["id"])),
                esc(text(&ext["name"])),
                icon("puzzlepiece.extension")
            );
        }
        bar += &self.button("pageMenu", "slider.horizontal.3", "Page Menu");
        bar += "</div>";
        bar
    }

    fn tab(&self, tab: &Value) -> String {
        let id = esc(text(&tab["id"]));
        let title = esc(&title(tab));
        let saved = tab["pinned"] == true || tab["favorite"] == true;
        let mut classes = String::from("tab");
        if tab["favorite"] == true {
            classes.push_str(" tile");
        }
        if saved {
            classes.push_str(" saved");
        }
        if tab["marked"] == true {
            classes.push_str(" marked");
        }
        if self.split.contains(&tab["id"]) {
            classes.push_str(" split");
        }
        let selected = tab["id"] == self.state["selected"];
        let mut row = format!(
            r#"<div class="{classes}" data-tab="{id}" draggable="true"><button data-cmd="select" aria-pressed="{selected}" title="{title}" aria-label="{title}"><span class=site>{}</span><span class=label>{title}</span></button>"#,
            site_icon(tab)
        );
        if tab["muted"] == true || tab["playing"] == true {
            row += &if tab["muted"] == true {
                self.button("mute", "speaker.slash", "Unmute")
            } else {
                self.button("mute", "speaker.wave.2", "Mute")
            };
        }
        row += &if saved {
            self.button("close", "minus", "Unload Tab")
        } else {
            self.button("close", "xmark", "Close Tab")
        };
        row += "</div>";
        row
    }

    // A collapsed folder still exposes the tabs currently on screen.
    fn rows(&self, parent: &str, pinned: bool, depth: usize, folded: bool) -> String {
        if depth > 32 {
            return String::new();
        }
        let mut rows = String::new();
        let unified = self.prefs["unifiedTabArea"] == true;
        let in_section = |v: &Value| {
            !parent.is_empty() || (!unified && v["pinned"].as_bool().unwrap_or(true)) == pinned
        };
        let mut children: Vec<_> = list(&self.state["folders"])
            .iter()
            .filter(|f| text(&f["parent"]) == parent && !text(&f["id"]).is_empty() && in_section(f))
            .map(|f| (f, true))
            .chain(
                list(&self.state["tabs"])
                    .iter()
                    .filter(|t| {
                        t["favorite"] != true
                            && text(&t["folder"]) == parent
                            && (!parent.is_empty() || (!unified && t["pinned"] == true) == pinned)
                    })
                    .map(|t| (t, false)),
            )
            .collect();
        children.sort_by_key(|(item, _)| item["index"].as_u64());
        // As in the sidebar on Mac, a split in one list occupies a single row.
        // Tabs in different folders stay in their own places.
        let halves: Vec<_> = self
            .split
            .iter()
            .filter_map(|id| {
                children
                    .iter()
                    .find(|(tab, folder)| !folder && tab["id"] == *id)
                    .map(|(t, _)| *t)
            })
            .collect();
        let combine = !self.horizontal && halves.len() >= 2 && halves.len() == self.split.len();
        let mut drew_split = false;
        for (item, folder) in children {
            if folder {
                let id = text(&item["id"]);
                let open = item["open"] == true;
                let dropdown = self.horizontal && self.prefs["horizontalFolderStyle"] != "sideways";
                if !folded {
                    let action = if dropdown {
                        "folderMenu"
                    } else {
                        "toggleFolder"
                    };
                    let arrow = if open || dropdown {
                        "chevron.down"
                    } else {
                        "chevron.right"
                    };
                    let _ = write!(
                        rows,
                        r#"<button class=folder data-cmd="{action}" data-folder="{}" aria-expanded="{}">{}<span>{}</span>{}</button>"#,
                        esc(id),
                        open && !dropdown,
                        folder_icon(item, open && !dropdown),
                        esc(text(&item["name"])),
                        icon(arrow)
                    );
                }
                let inner = self.rows(id, pinned, depth + 1, folded || !open || dropdown);
                if !inner.is_empty() {
                    let _ = write!(rows, "<div class=children>{inner}</div>");
                }
            } else if combine && self.split.contains(&item["id"]) {
                if !drew_split {
                    rows += "<div class=pair>";
                    for half in &halves {
                        rows += &self.tab(half);
                    }
                    rows += "</div>";
                    drew_split = true;
                }
            } else if !folded
                || item["id"] == self.state["selected"]
                || self.split.contains(&item["id"])
            {
                rows += &self.tab(item);
            }
        }
        rows
    }

    fn tools(&self) -> String {
        let menu = self.button("menu", "line.3.horizontal", "Menu");
        let toggle = self.button(
            "toggleSidebar",
            if self.prefs["sidebarSide"] == "right" {
                "sidebar.right"
            } else {
                "sidebar.left"
            },
            "Toggle Sidebar",
        );
        let mut nav = self.button("back", "arrow.left", "Back")
            + &self.button("forward", "arrow.right", "Forward");
        nav += &if self.active["loading"] == true {
            self.button("stop", "xmark", "Stop")
        } else {
            self.button("reload", "arrow.clockwise", "Reload")
        };
        let address = self.address();
        let downloads = self.button("downloads", "arrow.down.to.line", "Downloads");
        let favs: String = list(&self.state["tabs"])
            .iter()
            .filter(|t| t["favorite"] == true)
            .map(|t| self.tab(t))
            .collect();
        let name = if self.private {
            "Incognito"
        } else {
            self.space["name"].as_str().unwrap_or("Home")
        };
        let symbol = if self.private {
            "eyeglasses"
        } else {
            self.space["icon"].as_str().unwrap_or("bookmark.fill")
        };
        let profiles = list(&self.state["profiles"]);
        let profile = profiles
            .iter()
            .find(|p| p["id"] == self.space["profile"] && profiles.len() > 1 && !self.private)
            .map_or("", |p| text(&p["name"]));
        let header = format!(
            r#"<button class=space data-cmd="spacesMenu">{}<span>{}</span><small>{}</small>{}</button>"#,
            icon(symbol),
            esc(name),
            esc(profile),
            icon("chevron.down")
        );
        let pinned = self.rows("", true, 0, false);
        let tabs = self.rows("", false, 0, false);
        let mut bookmarks = String::new();
        if self.prefs["showBookmarksBar"] == true {
            bookmarks.push_str("<div class=bookmarks>");
            for (i, b) in list(&self.state["bookmarks"]).iter().enumerate() {
                let _ = write!(
                    bookmarks,
                    r#"<button data-cmd="bookmarkOpen" data-index="{i}" title="{}">{}<span>{}</span></button>"#,
                    esc(text(&b["url"])),
                    icon("bookmark"),
                    esc(text(&b["title"]))
                );
            }
            if list(&self.state["bookmarks"]).is_empty() {
                bookmarks += &self.button("bookmarks", "star", "Bookmarks");
            }
            bookmarks.push_str("</div>");
        }
        if self.horizontal {
            let add = self.button("newTab", "plus", "New Tab");
            let star = self.button("bookmark", "star", "Bookmark This Page");
            let line = if pinned.is_empty() && favs.is_empty() {
                ""
            } else {
                "<hr>"
            };
            return format!(
                r#"<div class=strip>{header}<div class=rows>{favs}{pinned}{line}{tabs}</div>{add}</div><div class=nav>{nav}{address}{star}{downloads}{menu}</div>{bookmarks}"#
            );
        }
        let add = self.button("addMenu", "plus", "New…");
        let mut spaces = String::new();
        if !self.private {
            for (i, s) in list(&self.state["spaces"]).iter().enumerate() {
                let _ = write!(
                    spaces,
                    r#"<button data-cmd="space" data-id="{}" aria-pressed="{}" title="{}">{}</button>"#,
                    esc(text(&s["id"])),
                    s == self.space,
                    self.help(&format!("space{}", i + 1), text(&s["name"])),
                    icon(s["icon"].as_str().unwrap_or("bookmark.fill"))
                );
            }
        }
        let line = if self.prefs["unifiedTabArea"] == true {
            ""
        } else {
            "<hr>"
        };
        let new_tab = format!(
            r#"<button class=new data-cmd="newTab" title="{}">{}New Tab</button>"#,
            self.help("newTab", "New Tab"),
            icon("plus")
        );
        let media = &self.state["media"];
        let player = if let Some(id) = media["id"].as_str() {
            let (action, symbol) = if media["playing"] == true {
                ("Pause", "Ⅱ")
            } else {
                ("Play", "▶")
            };
            let id = esc(id);
            let label = esc(text(&media["title"]));
            format!(
                r#"<div class=player>
              <button data-cmd="select" data-id="{id}" title="{label}"><span>{label}</span></button>
              <button data-cmd="mediaPrevious" data-id="{id}" title="Previous">⏮</button>
              <button data-cmd="mediaPlayPause" data-id="{id}" title="{action}">{symbol}</button>
              <button data-cmd="mediaNext" data-id="{id}" title="Next">⏭</button>
            </div>"#
            )
        } else {
            String::new()
        };
        format!(
            r#"<div class=nav>{menu}{toggle}<i></i>{nav}</div>{address}{bookmarks}<div class=favs>{favs}</div>{header}<div class=rows>{pinned}{line}{new_tab}{tabs}</div>{player}<footer>{downloads}<div class=spaces>{spaces}</div>{add}</footer><div id=grip></div>"#
        )
    }

    fn panes(&self) -> String {
        let state = self.state;
        let mut slots = String::new();
        let showing = if self.split.contains(&state["selected"]) {
            self.split
        } else if !self.active.is_null() {
            std::slice::from_ref(&state["selected"])
        } else {
            &[]
        };
        if showing.is_empty()
            || (showing.len() == 1 && matches!(text(&self.active["url"]), "" | "about:blank"))
        {
            let mut tiles = String::new();
            for tab in list(&state["tabs"])
                .iter()
                .filter(|t| t["favorite"] == true || t["pinned"] == true)
                .take(6)
            {
                let _ = write!(
                    tiles,
                    r#"<button data-cmd="select" data-id="{}"><span class=site>{}</span><span>{}</span></button>"#,
                    esc(text(&tab["id"])),
                    site_icon(tab),
                    esc(&title(tab))
                );
            }
            let name = if self.private { "Incognito" } else { "Tuff" };
            let cmd = if self.active.is_null() {
                "newTab"
            } else {
                "openLocation"
            };
            return format!(
                r#"<div class=start><section><h1><span class=logo></span>{name}</h1><button class=search data-cmd="{cmd}">{}Search or enter address…</button><div class=quick>{tiles}</div></section></div>"#,
                icon("magnifyingglass")
            );
        }
        for (i, id) in showing.iter().enumerate() {
            if i > 0 {
                slots += r#"<div class=separator role=separator tabindex=0 aria-label="Resize split" aria-orientation=vertical></div>"#;
            }
            let weight = state["weights"][i]
                .as_f64()
                .filter(|n| *n > 0.0)
                .unwrap_or(1.);
            let tab = list(&state["tabs"])
                .iter()
                .find(|t| t["id"] == *id)
                .unwrap_or(&Value::Null);
            let mut class = "pane".to_string();
            if showing.len() > 1 && *id == state["selected"] {
                class.push_str(" focused");
            }
            if matches!(text(&tab["url"]), "" | "about:blank") {
                let _ = write!(
                    slots,
                    r#"<div class="{class}" style="flex-grow:{weight}"><span class=logo></span><button class=search data-cmd="searchPane" data-id="{}">{}<span>Search or enter address…</span></button></div>"#,
                    esc(text(id)),
                    icon("magnifyingglass")
                );
                continue;
            }
            if tab["loading"] == true {
                class.push_str(" loading");
            }
            let _ = write!(
                slots,
                r#"<div class="{class}" style="flex-grow:{weight}" data-pane="{}"><span class=logo></span><span>{}</span></div>"#,
                esc(text(id)),
                esc(&title(tab))
            );
        }
        slots
    }

    fn theme(&self) -> (String, String) {
        let general = &self.state["settings"]["general"];
        let behavior = &self.state["settings"]["behavior"];
        let theme = &self.state["settings"]["theme"];
        let tint = color(text(&theme["tintHex"])).unwrap_or(0x0e1a1c);
        let rgb = if self.private {
            0x201e2b
        } else if theme["useSpaceColors"] == false {
            tint
        } else {
            color(text(&self.space["colorHex"])).unwrap_or(tint)
        };
        let luma = ((rgb >> 16) * 2126 + ((rgb >> 8) & 255) * 7152 + (rgb & 255) * 722) / 10000;
        let dark = match text(&theme["appearance"]) {
            "light" => false,
            "dark" => true,
            _ => luma < 141,
        };
        let mut class = if self.horizontal {
            "horizontal"
        } else {
            "vertical"
        }
        .to_owned();
        let seamless =
            theme["style"] == "seamless" || (self.private && theme["incognitoSeamless"] == true);
        for (on, name) in [
            (!dark, "light"),
            (self.state["standalone"] == true, "standalone"),
            (self.private, "incognito"),
            (self.prefs["sidebarSide"] == "right", "right"),
            (self.prefs["alwaysShowCloseButton"] == true, "show-close"),
            (self.prefs["horizontalTabOverflow"] == "shrink", "shrink"),
            (self.prefs["compactRows"] == true, "compact"),
            (general["reduceMotion"] == true, "still"),
            (
                self.state["sidebarVisible"] == false && !self.horizontal,
                "collapsed",
            ),
            (behavior["peekSidebarOnEdge"] != false, "peek"),
            (
                self.horizontal && behavior["hideTopBar"] == true,
                "hide-top",
            ),
            (theme["style"] == "solid" || seamless, "solid"),
            (theme["loadingIndicator"] == "spinner", "spin-only"),
            (theme["loadingIndicator"] == "edge", "edge"),
        ] {
            if on {
                class.push(' ');
                class.push_str(name);
            }
        }
        let px = |key: &str, default: f64| {
            if seamless {
                0.0
            } else {
                theme[key].as_f64().unwrap_or(default).clamp(0., 36.)
            }
        };
        let inset = px("cardInset", 8.);
        let radius = px("cardRadius", 12.);
        let width = general["sidebarWidth"]
            .as_f64()
            .unwrap_or(256.)
            .clamp(200., 420.);
        let speed = match text(&general["animationSpeed"]) {
            "relaxed" => 240,
            "snappy" => 95,
            _ => 155,
        };
        let sheen = theme["sheen"].as_f64().unwrap_or(0.5).clamp(0., 1.) * 0.12;
        let style = format!(
            "--tint:#{rgb:06x};--inset:{inset}px;--radius:{radius}px;--width:{width}px;--speed:{speed}ms;--sheen:{sheen}"
        );
        (class, style)
    }
}

/// The bar, menu and local suggestions only use top-level titles and URLs.
/// Keep folders and separators in place because bar clicks use array indices.
pub fn bookmarks(mut items: Vec<Value>) -> Value {
    for item in &mut items {
        if let Some(fields) = item.as_object_mut() {
            fields.retain(|key, _| matches!(key.as_str(), "title" | "url"));
        }
    }
    Value::Array(items)
}

pub fn render(state: &Value) -> String {
    let window = Window::new(state);
    let (class, style) = window.theme();
    // Keep host-only settings, navigation stacks and image data out of the
    // command index. The address field uses the original URL, never its label.
    let tabs: Vec<_> = list(&state["tabs"])
        .iter()
        .map(|t| {
            json!({
                "id":t["id"], "url":t["url"], "title":title(t), "customTitle":t["customTitle"],
                "pinned":t["pinned"], "favorite":t["favorite"], "muted":t["muted"],
                "folder":t["folder"], "lastActive":t["lastActive"], "marked":t["marked"]
            })
        })
        .collect();
    let settings = &state["settings"];
    let view = json!({
        "class":class,"style":style,"tools":window.tools(),"panes":window.panes(),
        "commands":state["commands"],"selected":state["selected"],"tabs":tabs,
        "spaces":state["spaces"],"currentSpace":state["currentSpace"],"profiles":state["profiles"],
        "folders":state["folders"],"extensions":state["extensions"],"bookmarks":state["bookmarks"],
        "split":state["split"],"private":window.private,"horizontal":window.horizontal,
        "search":settings["search"],"engine":settings["general"]["searchEngine"],
        "unified":window.prefs["unifiedTabArea"],"showBookmarks":window.prefs["showBookmarksBar"],
        "hideTop":settings["behavior"]["hideTopBar"]
    });
    // This is an ExecuteScript argument, not an inline <script>. Quoting it as
    // JSON also keeps dictionary keys such as "__proto__" ordinary data.
    format!(
        "window.tuffRender(JSON.parse({}))",
        Value::String(view.to_string())
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_contained_document_fits_webview() {
        let page = html();
        assert!(page.encode_utf16().count() * 2 < 2 * 1024 * 1024);
        assert!(page.contains("default-src 'none'"));
        assert!(page.contains("window.tuffRender"));
        assert!(!page.contains("@icons"));
    }

    #[test]
    fn bookmark_bar_keeps_positions_without_sending_folder_contents() {
        let items = bookmarks(vec![
            json!({"id":"f","title":"Work & Play","children":[
                {"title":"Nested","url":"https://nested.test/"}
            ]}),
            json!({"id":"s","title":"","separator":true}),
            json!({"id":"b","title":"Home","url":"https://home.test/"}),
        ]);
        assert_eq!(
            items,
            json!([{"title":"Work & Play"},{"title":""},{"title":"Home","url":"https://home.test/"}])
        );
        let state = json!({"bookmarks":items,"settings":{"tabs":{"showBookmarksBar":true}}});
        let tools = Window::new(&state).tools();
        assert!(tools.contains("Work &amp; Play"));
        assert!(tools.contains(r#"data-index="2" title="https://home.test/""#));
        assert!(!render(&state).contains("nested.test"));
    }

    #[test]
    fn titles_and_icon_urls_cannot_supply_markup_or_fetch_images() {
        let state = json!({"tabs":[{"id":"x", "url":"https://www.example.com/","title":"<img src=x> & '\"",
            "favicon":"https://example.org/icon.png","backForward":{"private":"secret"}}],"selected":"x"});
        let w = Window::new(&state);
        let tools = w.tools();
        assert!(tools.contains("&lt;img src=x&gt; &amp; &#39;&quot;"));
        assert!(!tools.contains("example.org"));
        assert!(!render(&state).contains("secret"));
        assert!(tools.contains(">example.com<"));
    }

    #[test]
    fn saved_sidebar_preferences_and_incognito_layout_are_independent() {
        let mut state = json!({"private":true, "sidebarVisible":false,
            "settings":{"tabs":{"layout":"vertical","incognitoLayout":"horizontal","sidebarSide":"right"},
            "general":{"sidebarWidth":317},"theme":{"tintHex":"#fefefe"}}});
        let w = Window::new(&state);
        assert!(w.horizontal);
        assert!(w.tools().contains("Incognito"));
        assert!(!w.theme().0.contains("collapsed"));
        state["private"] = json!(false);
        let (class, style) = Window::new(&state).theme();
        assert!(class.contains("right") && class.contains("collapsed") && class.contains("light"));
        assert!(style.contains("--width:317px"));
    }

    #[test]
    fn empty_split_panes_can_search_without_covering_their_button_with_a_webview() {
        let state = json!({"tabs":[{"id":"a","url":"https://example.org/"},{"id":"b"},{"id":"c","url":"about:blank"}],
            "selected":"a","split":["a","b","c"],"weights":[0.4,0.3,0.3]});
        let panes = Window::new(&state).panes();
        assert_eq!(panes.matches("data-pane=").count(), 1);
        assert!(panes.contains(r#"data-pane="a""#));
        for id in ["b", "c"] {
            assert!(panes.contains(&format!(r#"data-cmd="searchPane" data-id="{id}""#)));
        }
        assert_eq!(panes.matches("flex-grow:0.3").count(), 2);
    }

    #[test]
    fn folded_folder_keeps_the_selected_tab_and_split_geometry() {
        let mut state = json!({"tabs":[{"id":"a","url":"https://a.test","folder":"f"},
            {"id":"b","url":"https://b.test","folder":"f"},{"id":"c","folder":"f"}],
            "folders":[{"id":"f","name":"Pinned","open":false}],"selected":"b",
            "split":["a","b"],"weights":[0.3,0.7]});
        for layout in ["vertical", "horizontal"] {
            state["settings"]["tabs"]["layout"] = json!(layout);
            let w = Window::new(&state);
            let tools = w.tools();
            assert_eq!(tools.contains("class=pair"), layout == "vertical");
            assert!(tools.contains("data-tab=\"b\""));
            assert!(!tools.contains("data-tab=\"c\""));
            assert_eq!(w.panes().matches("data-pane=").count(), 2);
            assert!(w.panes().contains("flex-grow:0.7"));
        }
        state["selected"] = json!("c");
        assert!(!Window::new(&state).panes().contains("data-pane="));
    }
}
