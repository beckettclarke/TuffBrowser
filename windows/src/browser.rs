//! Window-local state. The host owns pages, settings and file I/O. Lists store IDs so
//! moving a row never replaces a live tab or copies its navigation history.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::collections::{HashMap, HashSet};
use url::Url;
use uuid::Uuid;

mod history;
mod import;
mod session;
mod sidebar;
mod sync;
#[cfg(test)]
mod tests;
use sidebar::{Place, Section};

type Fields = Map<String, Value>;
type List = Vec<String>;
const MAX_PANES: usize = 4;
const APPLE_EPOCH: f64 = 978_307_200.0;

fn now() -> f64 {
    chrono::Utc::now().timestamp_micros() as f64 / 1e6 - APPLE_EPOCH
}

fn guid() -> String {
    Uuid::new_v4().to_string().to_ascii_uppercase()
}

fn key(s: &str) -> String {
    Uuid::parse_str(s)
        .map(|u| u.to_string().to_ascii_uppercase())
        .unwrap_or_else(|_| s.to_owned())
}

fn text(v: &Value) -> Option<String> {
    v.as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

fn ids(v: &Value) -> List {
    array(v).iter().filter_map(Value::as_str).map(key).collect()
}

fn array(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn blank(url: &str) -> bool {
    matches!(url, "" | "about:blank")
}

#[derive(Clone, Default)]
struct Page {
    opener: Option<String>,
    history: Option<history::LiveHistory>,
    navigating: bool,
    muted: bool,
    awake: bool,
    playing: bool,
    loading: bool,
    floating: bool,
    camera: bool,
    microphone: bool,
    unsaved: bool,
}

impl Page {
    fn detach(&mut self) {
        *self = Self {
            muted: self.muted,
            opener: self.opener.take(),
            ..Self::default()
        };
    }

    fn busy(&self) -> bool {
        self.playing
            || self.loading
            || self.floating
            || self.camera
            || self.microphone
            || self.unsaved
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Tab {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<String>,
    title: String,
    #[serde(rename = "homeURL", skip_serializing_if = "Option::is_none")]
    home: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    custom_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    favicon: Option<String>,
    #[serde(default = "now")]
    last_active: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    back_forward: Option<Value>,
    #[serde(flatten)]
    extra: Fields,
    #[serde(skip)]
    page: Page,
}

impl Tab {
    fn new(url: Option<String>) -> Self {
        Self {
            id: guid(),
            url,
            last_active: now(),
            ..Self::default()
        }
    }

    fn address(&self) -> &str {
        self.url.as_deref().unwrap_or_default()
    }

    fn web(&self) -> bool {
        Url::parse(self.address()).is_ok_and(|u| matches!(u.scheme(), "http" | "https" | "file"))
    }

    fn set_home(&mut self, home: Option<String>) {
        if self.home != home {
            self.extra.remove("homeLanding");
            self.home = home;
        }
    }

    fn return_home(&mut self) {
        if self.home.is_some() && self.home != self.url {
            self.url.clone_from(&self.home);
            self.title.clear();
        }
        self.clear_history();
        self.page = Page::default();
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Profile {
    id: String,
    name: String,
    icon: String,
    #[serde(skip)]
    favorites: List,
    #[serde(flatten)]
    extra: Fields,
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Folder {
    id: String,
    name: String,
    open: bool,
    #[serde(skip)]
    items: List,
    #[serde(flatten)]
    extra: Fields,
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Split {
    tabs: List,
    weights: Vec<f64>,
    #[serde(flatten)]
    extra: Fields,
}

impl Split {
    fn even(&mut self) {
        self.weights = vec![1.0 / self.tabs.len().max(1) as f64; self.tabs.len()];
    }

    fn valid(&self) -> bool {
        (2..=MAX_PANES).contains(&self.tabs.len())
            && self.weights.len() == self.tabs.len()
            && self.weights.iter().all(|w| *w > 0.0 && w.is_finite())
            && self.tabs.iter().collect::<HashSet<_>>().len() == self.tabs.len()
    }

    fn partner(&self, id: &str) -> Option<String> {
        let at = self.tabs.iter().position(|t| t == id)?;
        self.tabs
            .get(at + 1)
            .or_else(|| self.tabs.get(at.checked_sub(1)?))
            .cloned()
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Space {
    id: String,
    name: String,
    icon: String,
    color_hex: String,
    profile: String,
    #[serde(skip)]
    pinned: List,
    #[serde(skip)]
    tabs: List,
    #[serde(skip_serializing_if = "Option::is_none")]
    selected: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    split: Option<Split>,
    #[serde(flatten)]
    extra: Fields,
}

impl Space {
    fn visible_split(&self) -> Option<&Split> {
        let selected = self.selected.as_ref()?;
        self.split.as_ref().filter(|s| s.tabs.contains(selected))
    }

    fn prune_split(&mut self, keep: impl Fn(&str) -> bool) {
        if let Some(split) = &mut self.split {
            split.tabs.retain(|id| keep(id));
            if split.tabs.len() < 2 {
                self.split = None;
            } else if split.tabs.len() != split.weights.len() {
                split.even();
            }
        }
    }
}

#[derive(Clone)]
pub struct Browser {
    private: bool,
    settings: Value,
    profiles: Vec<Profile>,
    spaces: Vec<Space>,
    current: usize,
    sidebar_visible: bool,
    tabs: HashMap<String, Tab>,
    folders: HashMap<String, Folder>,
    // Extra fields on the {tab: ...} / {folder: ...} wrappers survive a move.
    wrappers: HashMap<String, Fields>,
    closed: Vec<Value>,
    archived: Vec<Value>,
    window: Fields,
    marked: HashSet<String>,
    anchor: Option<String>,
}

impl Default for Browser {
    fn default() -> Self {
        Self::new(false)
    }
}

impl Browser {
    fn empty() -> Self {
        Self {
            private: false,
            settings: Value::Null,
            profiles: vec![],
            spaces: vec![],
            current: 0,
            sidebar_visible: true,
            tabs: HashMap::new(),
            folders: HashMap::new(),
            wrappers: HashMap::new(),
            closed: vec![],
            archived: vec![],
            window: Fields::new(),
            marked: HashSet::new(),
            anchor: None,
        }
    }

    pub fn new(private: bool) -> Self {
        let mut b = Self {
            private,
            ..Self::empty()
        };
        b.window.insert("windowID".into(), json!(guid()));
        b.ensure_space();
        b
    }

    /// A separate window shares the profile's web data, never its tab list.
    /// Installed apps use their own ID and may have no profile icon.
    pub fn for_profile(profile: &Value) -> Self {
        let mut b = Self::new(false);
        let p = &mut b.profiles[0];
        if let Some(id) = text(&profile["id"]) {
            p.id = key(&id);
            b.spaces[0].profile.clone_from(&p.id);
        }
        if let Some(name) = text(&profile["name"]) {
            p.name = name;
        }
        if let Some(icon) = text(&profile["icon"]) {
            p.icon = icon;
        }
        b
    }

    fn space(&self) -> &Space {
        &self.spaces[self.current]
    }

    pub fn selected(&self) -> Option<String> {
        self.space().selected.clone()
    }

    pub fn profile(&self) -> String {
        self.space().profile.clone()
    }

    /// Settings services use the tab's profile. Reusing a tab in another
    /// space would switch the user away from the space they want to edit.
    pub fn settings_tab(&self) -> Option<String> {
        self.order(self.current)
            .into_iter()
            .find(|id| crate::launch::internal(self.tabs[id].address()) == Some("settings"))
    }

    pub fn archived(&self) -> &[Value] {
        &self.archived
    }

    pub fn closed(&self) -> &[Value] {
        &self.closed
    }

    fn profile_index(&self, space: usize) -> usize {
        self.profiles
            .iter()
            .position(|p| p.id == self.spaces[space].profile)
            .unwrap_or(0)
    }

    fn space_index(&self, id: &str) -> Option<usize> {
        self.spaces.iter().position(|s| s.id == id)
    }

    fn unified(&self) -> bool {
        self.settings["tabs"]["unifiedTabArea"] == true
    }

    fn visible(&self) -> List {
        self.space()
            .visible_split()
            .map(|s| s.tabs.clone())
            .unwrap_or_else(|| self.selected().into_iter().collect())
    }

    fn looked(&mut self) {
        let time = now();
        for id in self.visible() {
            let selected = self.space().selected.as_ref() == Some(&id);
            if let Some(t) = self.tabs.get_mut(&id) {
                t.last_active = if selected { time } else { time - 0.001 };
            }
        }
    }

    fn focus(&mut self, space: usize, selected: Option<String>) {
        self.current = space;
        self.marked.clear();
        self.anchor.clone_from(&selected);
        if let Some(t) = selected.as_ref().and_then(|id| self.tabs.get_mut(id)) {
            t.last_active = now();
            t.page.awake = true;
        }
        self.spaces[space].selected = selected;
    }

    fn select(&mut self, id: &str) -> bool {
        if !self.tabs.contains_key(id) {
            return false;
        }
        let Some(place) = self.locate(id) else {
            return false;
        };
        let Some(space) = self.owner(place.section) else {
            return false;
        };
        self.looked();
        self.focus(space, Some(id.to_owned()));
        true
    }

    fn switch(&mut self, index: usize) -> bool {
        if index >= self.spaces.len() || index == self.current {
            return false;
        }
        self.looked();
        self.focus(index, self.spaces[index].selected.clone());
        true
    }

    fn open(&mut self, args: &Value, split: bool) -> bool {
        let opener = args["opener"]
            .as_str()
            .map(key)
            .filter(|id| self.tabs.contains_key(id));
        let from = opener.as_deref().and_then(|id| self.locate(id));
        let space = if let Some(id) = args["space"].as_str() {
            let Some(i) = self.space_index(&key(id)) else {
                return false;
            };
            i
        } else {
            from.as_ref()
                .and_then(|p| self.owner(p.section))
                .unwrap_or(self.current)
        };
        let mut tab = Tab::new(text(&args["url"]));
        tab.title = text(&args["title"]).unwrap_or_default();
        tab.page.opener.clone_from(&opener);
        let id = tab.id.clone();
        let mut place = Place::root(Section::Tabs(space));
        if self.settings["tabs"]["newTabPosition"] != "bottom" {
            place.at = 0;
        }
        if let Some(mut p) = from.filter(|p| p.section == Section::Tabs(space)) {
            p.at += 1;
            while self
                .list(&p)
                .get(p.at)
                .and_then(|id| self.tabs.get(id))
                .is_some_and(|t| t.page.opener == opener)
            {
                p.at += 1;
            }
            place = p;
        }
        self.tabs.insert(id.clone(), tab);
        self.insert(&place, id.clone());
        if split && space == self.current && self.selected().is_some() {
            return self.split_action("split", &id, args);
        }
        if args["background"] != true {
            self.looked();
            self.focus(space, Some(id));
        }
        true
    }

    fn duplicate(&mut self, id: &str) -> bool {
        let Some(mut place) = self.locate(id) else {
            return false;
        };
        let Some(tab) = self.tabs.get(id) else {
            return false;
        };
        let mut copy = Tab::new(tab.url.clone());
        copy.title.clone_from(&tab.title);
        copy.custom_title.clone_from(&tab.custom_title);
        copy.favicon.clone_from(&tab.favicon);
        copy.back_forward.clone_from(&tab.back_forward);
        let space = self.owner(place.section).unwrap_or(self.current);
        if !matches!(place.section, Section::Tabs(_)) {
            place = Place::root(Section::Tabs(space));
            place.at = 0;
        } else {
            place.at += 1;
        }
        let copy_id = copy.id.clone();
        self.tabs.insert(copy_id.clone(), copy);
        self.insert(&place, copy_id.clone());
        self.select(&copy_id)
    }

    fn neighbour(&self, id: &str, space: usize) -> Option<String> {
        let s = &self.spaces[space];
        if let Some(partner) = s.split.as_ref().and_then(|v| v.partner(id)) {
            return Some(partner);
        }
        let policy = &self.settings["tabs"]["afterClose"];
        let open = self.flat(&s.tabs);
        if policy != "recent"
            && let Some(at) = open.iter().position(|t| t == id)
        {
            let above = at.checked_sub(1).map(|i| &open[i]);
            let below = open.get(at + 1);
            let opener = self.tabs.get(id).and_then(|t| t.page.opener.as_ref());
            return if policy == "above" || (opener.is_some() && opener == above) {
                above.or(below)
            } else {
                below.or(above)
            }
            .cloned();
        }
        self.order(space)
            .into_iter()
            .filter(|t| t != id)
            .filter(|t| {
                if policy == "recent" {
                    !blank(self.tabs[t].address())
                } else {
                    self.tabs[t].page.awake
                }
            })
            .max_by(|a, b| {
                self.tabs[a]
                    .last_active
                    .total_cmp(&self.tabs[b].last_active)
            })
    }

    fn close(&mut self, id: &str, remove: bool, record: bool, archive: bool) -> bool {
        let Some(p) = self.locate(id) else {
            return false;
        };
        let Some(tab) = self.tabs.get(id) else {
            return false;
        };
        let ordinary = matches!(p.section, Section::Tabs(_));
        if archive && (!ordinary || tab.home.is_some() || self.private || tab.page.busy()) {
            return false;
        }
        let space = self.owner(p.section).unwrap_or(self.current);
        let selected = self.space().selected.as_deref() == Some(id);
        for i in 0..self.spaces.len() {
            if self.spaces[i].selected.as_deref() == Some(id) {
                self.spaces[i].selected = self.neighbour(id, i);
            }
            self.spaces[i].prune_split(|t| t != id);
        }
        self.marked.remove(id);
        if ordinary || remove {
            let at = if !ordinary {
                0
            } else if p.parent.is_some() {
                self.top_index(space, id) + 1
            } else {
                p.at
            };
            self.list_mut(&p).remove(p.at);
            let tab = self.tabs.remove(id).unwrap();
            self.wrappers.remove(id);
            if record || archive {
                self.record(&tab, space, at, archive);
            }
            for other in self
                .tabs
                .values_mut()
                .filter(|t| t.page.opener.as_deref() == Some(id))
            {
                other.page.opener.clone_from(&tab.page.opener);
            }
        } else if let Some(tab) = self.tabs.get_mut(id) {
            tab.return_home();
        }
        if selected {
            self.focus(self.current, self.selected());
        }
        true
    }

    // Resolve the selection once, before checking editors or prompting.
    pub(crate) fn close_targets(&self, cmd: &str, target: Option<&str>) -> List {
        if cmd == "closeTab" && target.is_none() && self.marked.len() > 1 {
            self.order(self.current)
                .into_iter()
                .filter(|t| self.marked.contains(t))
                .collect()
        } else {
            target
                .or(self.space().selected.as_deref())
                .map(|id| self.together(&key(id)))
                .unwrap_or_default()
        }
    }

    pub(crate) fn close_tabs(&mut self, group: &[String], remove: bool, record: bool) -> bool {
        let mut changed = false;
        for id in group {
            changed |= self.close(id, remove, record, false);
        }
        changed
    }

    pub fn duplicate_tabs(&self) -> List {
        let visible = self.visible();
        let open: HashSet<_> = self
            .flat(&self.space().tabs)
            .into_iter()
            .filter(|id| !self.is_pin(id))
            .collect();
        let mut groups: HashMap<String, List> = HashMap::new();
        for id in self.order(self.current) {
            let url = self.tabs[&id].address();
            if blank(url) {
                continue;
            }
            let key = duplicate_key(url);
            groups.entry(key).or_default().push(id);
        }
        let mut close = HashSet::new();
        for group in groups.values().filter(|g| g.len() > 1) {
            let keep = group
                .iter()
                .find(|id| self.space().selected.as_ref() == Some(id))
                .or_else(|| group.iter().find(|id| !open.contains(*id)))
                .or_else(|| {
                    group.iter().max_by(|a, b| {
                        self.tabs[*a]
                            .last_active
                            .total_cmp(&self.tabs[*b].last_active)
                    })
                });
            close.extend(
                group
                    .iter()
                    .filter(|id| {
                        Some(*id) != keep
                            && open.contains(*id)
                            && !visible.contains(id)
                            && !self.tabs[*id].page.busy()
                    })
                    .cloned(),
            );
        }
        self.order(self.current)
            .into_iter()
            .filter(|id| close.contains(id))
            .collect()
    }

    fn split_action(&mut self, cmd: &str, id: &str, args: &Value) -> bool {
        let Some(shown) = self.selected() else {
            return false;
        };
        let here = self.order(self.current);
        let mut split = self
            .space()
            .visible_split()
            .cloned()
            .unwrap_or_else(|| Split {
                tabs: vec![shown.clone()],
                weights: vec![1.0],
                ..Split::default()
            });
        let at = split.tabs.iter().position(|t| *t == shown).unwrap();
        let mut focus = shown.clone();
        match cmd {
            "split" | "splitPair" | "splitPlace" => {
                if !here.iter().any(|t| t == id) {
                    return false;
                }
                focus = id.to_string();
                if cmd == "splitPair" {
                    let Some(target) = args["target"]
                        .as_str()
                        .map(key)
                        .filter(|t| t != id && here.contains(t))
                    else {
                        return false;
                    };
                    split.tabs = vec![target, focus.clone()];
                    split.even();
                } else if cmd == "splitPlace" && split.tabs.len() > 1 {
                    let pane =
                        (args["pane"].as_u64().unwrap_or(0) as usize).min(split.tabs.len() - 1);
                    if let Some(from) = split.tabs.iter().position(|t| t == id) {
                        split.tabs.swap(from, pane);
                        split.weights.swap(from, pane);
                    } else {
                        split.tabs[pane] = focus.clone();
                    }
                } else if split.tabs.contains(&focus) {
                    return false;
                } else if split.tabs.len() == MAX_PANES {
                    split.tabs[(at + 1) % MAX_PANES] = focus.clone();
                } else {
                    let index = if cmd == "splitPlace" && args["pane"] == 0 {
                        0
                    } else {
                        at + 1
                    };
                    split.tabs.insert(index, focus.clone());
                    split.even();
                }
            }
            _ if split.tabs.len() == 1 => return false,
            "splitFocus" => return self.select(&split.tabs[(at + 1) % split.tabs.len()]),
            "splitSwap" => {
                split.tabs.reverse();
                split.weights.reverse();
            }
            "splitClose" => split.tabs.clear(),
            "splitLeave" | "leaveSplit" => {
                let Some(other) = split.partner(id) else {
                    return false;
                };
                if shown == id {
                    focus = other;
                }
                split.tabs.retain(|t| t != id);
                split.even();
            }
            "splitResize" | "splitWeights" => {
                let Ok(weights) = serde_json::from_value::<Vec<f64>>(args["weights"].clone())
                else {
                    return false;
                };
                split.weights = weights;
                let total = split.weights.iter().sum::<f64>();
                if !split.valid() || !total.is_finite() {
                    return false;
                }
                for weight in &mut split.weights {
                    *weight /= total;
                }
            }
            _ => return false,
        }
        self.looked();
        self.spaces[self.current].split = (split.tabs.len() > 1).then_some(split);
        self.focus(self.current, Some(focus));
        true
    }

    fn select_by_number(&mut self, cmd: &str) -> bool {
        let tabs = self.order(self.current);
        let Some(n) = cmd
            .chars()
            .last()
            .and_then(|c| c.to_digit(10))
            .filter(|n| *n > 0)
        else {
            return false;
        };
        if cmd == format!("space{n}") {
            return self.switch(n as usize - 1);
        }
        if cmd != format!("tab{n}") {
            return false;
        }
        let tab = if n == 9 {
            tabs.last()
        } else {
            tabs.get(n as usize - 1)
        };
        tab.is_some_and(|id| self.select(id))
    }

    /// Returns false for a stale ID, an unavailable command, or invalid arguments.
    /// IDs are optional for commands that operate on the selected tab.
    pub fn action(&mut self, cmd: &str, args: &Value) -> bool {
        if !args["id"].is_null() && !args["id"].is_string() {
            return false;
        }
        let target = args["id"].as_str().map(key);
        let selected = self.selected();
        let id = target
            .as_deref()
            .or(selected.as_deref())
            .unwrap_or_default();
        match cmd {
            "configure" => {
                if !args.is_object() {
                    return false;
                }
                self.settings = args.clone();
                self.apply_area();
                true
            }
            "prepareNewTab" => {
                let prefs = &self.settings["tabs"];
                let layout = if self.private {
                    "incognitoLayout"
                } else {
                    "layout"
                };
                let option = if prefs[layout] == "horizontal" {
                    "newTabPageHorizontal"
                } else {
                    "newTabPageVertical"
                };
                prefs[option] == true
                    && !selected
                        .as_ref()
                        .is_some_and(|id| blank(self.tabs[id].address()))
                    && self.open(&Value::Null, false)
            }
            "open" | "newTab" => self.open(args, false),
            "split" if target.is_none() && text(&args["url"]).is_some() => self.open(args, true),
            "select" => self.click(id, args),
            "closeTab" | "close" | "remove" => {
                let group = self.close_targets(cmd, target.as_deref());
                self.close_tabs(&group, cmd == "remove", args["record"] != false)
            }
            "clearTabs" => {
                let tabs = self.flat(&self.space().tabs);
                for t in tabs.iter().filter(|t| Some(*t) != selected.as_ref()) {
                    self.close(t, false, true, false);
                }
                true
            }
            "closeDuplicates" => {
                // The host may still be checking other tabs for unsaved edits.
                // Recompute eligibility in case a checked tab is now visible.
                let checked = args
                    .get("checked")
                    .map(|v| ids(v).into_iter().collect::<HashSet<_>>());
                let mut changed = false;
                for tab in self.duplicate_tabs() {
                    if checked.as_ref().is_none_or(|set| set.contains(&tab)) {
                        changed |= self.close(&tab, false, true, false);
                    }
                }
                changed
            }
            "reopen" | "reopenTab" | "reopenClosedTab" | "reopenArchived" => {
                self.reopen(target.as_deref(), cmd == "reopenArchived")
            }
            "forgetArchived" => {
                let before = self.archived.len();
                self.archived.retain(|tab| tab["id"] != id);
                self.archived.len() != before
            }
            "archive" => self.close(id, false, false, true),
            "archiveIdle" => {
                let mut changed = self.expire_archive();
                for t in self.tabs_to_archive() {
                    changed |= self.close(&t, false, false, true);
                }
                changed
            }
            "forgetClosed" | "clearHistory" => {
                let profile = args["profile"]
                    .as_str()
                    .or_else(|| args["profileId"].as_str())
                    .map(key)
                    .or(target)
                    .unwrap_or_else(|| self.profile());
                self.forget(&profile, None);
                true
            }
            "duplicate" => self.duplicate(id),
            "nextTab" | "previousTab" => {
                let tabs = self.order(self.current);
                if tabs.is_empty() {
                    return false;
                }
                let step = if cmd == "nextTab" { 1 } else { tabs.len() - 1 };
                let at = tabs
                    .iter()
                    .position(|t| Some(t) == selected.as_ref())
                    .map_or(0, |i| (i + step) % tabs.len());
                self.select(&tabs[at])
            }
            "navigate" | "update" | "mute" | "back" | "forward" | "goTo" | "setHome" | "goHome"
            | "sleep" => self
                .tabs
                .get_mut(id)
                .is_some_and(|tab| tab.change(cmd, args)),
            "toggleSidebar" => {
                self.sidebar_visible = !self.sidebar_visible;
                true
            }
            "space" | "spaces.switch" => self.space_index(id).is_some_and(|i| self.switch(i)),
            "nextSpace" => self.switch(self.current + 1),
            "previousSpace" => self.current > 0 && self.switch(self.current - 1),
            "newSpace" | "spaces.add" | "spaces.update" | "spaces.remove" | "deleteSpace"
            | "moveSpace" | "profiles.add" | "newProfile" | "profiles.rename"
            | "profiles.remove" | "deleteProfile" | "setProfile" => {
                self.manage(cmd, target.as_deref(), args)
            }
            "split" | "splitFocus" | "splitClose" | "splitSwap" | "splitLeave" | "leaveSplit"
            | "splitResize" | "splitWeights" | "splitPair" | "splitPlace" => {
                self.split_action(cmd, id, args)
            }
            "favorite" | "pin" | "move" | "takeOut" => self.move_items(cmd, id, args),
            "newFolder" => self.new_folder(args),
            "toggleFolder" | "deleteFolder" | "ungroup" | "renameFolder" | "rename" => {
                self.edit_item(cmd, id, args)
            }
            "sync" => {
                self.apply_sync(args);
                true
            }
            _ => self.select_by_number(cmd),
        }
    }
}

fn duplicate_key(url: &str) -> String {
    let Ok(mut parsed) = Url::parse(url) else {
        return url.to_owned();
    };
    if !parsed
        .fragment()
        .is_some_and(|f| f.starts_with('/') || f.starts_with('!'))
    {
        parsed.set_fragment(None);
    }
    parsed.to_string()
}
