//! SessionSnapshot is shared with the Mac. Folder and space snapshots carry both
//! their ordered trees and flat compatibility copies. Read only one of the two.
use super::*;

fn objects(v: Value) -> Vec<Value> {
    match v {
        Value::Array(a) => a.into_iter().filter(Value::is_object).collect(),
        _ => vec![],
    }
}

fn take(v: &mut Value, k: &str) -> Value {
    v.as_object_mut()
        .and_then(|o| o.remove(k))
        .unwrap_or_default()
}

// A damaged label or icon should not discard the whole subtree it describes.
fn text_fields(v: &mut Value, fields: &[&str]) {
    for field in fields {
        if v.get(field).is_some_and(|value| !value.is_string()) {
            take(v, field);
        }
    }
}

fn list(v: &mut Value, tree: &str, flat: &str) -> Vec<Value> {
    let ordered = take(v, tree);
    let tabs = take(v, flat);
    if ordered.is_array() {
        objects(ordered)
    } else {
        objects(tabs)
            .into_iter()
            .map(|t| json!({"tab":t}))
            .collect()
    }
}

fn claim(v: &mut Value, seen: &mut HashSet<String>) -> Option<String> {
    if !v.is_object() {
        return None;
    }
    let id = text(&v["id"]).map(|s| key(&s)).unwrap_or_else(guid);
    if !seen.insert(id.clone()) {
        return None;
    }
    v["id"] = json!(id);
    Some(id)
}

fn restore_closed(v: Value, archived: bool) -> Vec<Value> {
    let date = if archived { "archivedAt" } else { "closedAt" };
    let mut entries = objects(v);
    entries.retain(|t| text(&t["url"]).is_some());
    for entry in &mut entries {
        entry["id"] = json!(entry["id"].as_str().map(key).unwrap_or_else(guid));
        for k in ["profileID", "spaceID"] {
            if let Some(s) = entry[k].as_str() {
                entry[k] = json!(key(s));
            }
        }
        if !entry[date].is_number() {
            entry[date] = json!(now());
        }
    }
    entries
}

impl Browser {
    pub fn restore(mut saved: Value) -> Self {
        let mut b = Self {
            current: take(&mut saved, "currentSpace")
                .as_u64()
                .unwrap_or_default() as usize,
            sidebar_visible: take(&mut saved, "sidebarVisible").as_bool().unwrap_or(true),
            closed: restore_closed(take(&mut saved, "closedTabs"), false),
            archived: restore_closed(take(&mut saved, "archivedTabs"), true),
            ..Self::empty()
        };
        let mut seen = HashSet::new();
        let legacy = take(&mut saved, "favorites");
        let mut profiles = objects(take(&mut saved, "profiles"));
        if profiles.is_empty() {
            profiles.push(
                json!({"id":guid(),"name":"Personal","icon":"person.fill","favorites":legacy}),
            );
        }
        for mut profile in profiles {
            if claim(&mut profile, &mut seen).is_none() {
                continue;
            }
            text_fields(&mut profile, &["name", "icon"]);
            let favorites = objects(take(&mut profile, "favorites"));
            let Ok(mut p) = serde_json::from_value::<Profile>(profile) else {
                continue;
            };
            p.favorites = favorites
                .into_iter()
                .filter_map(|t| b.restore_tab(t, true, &mut seen))
                .collect();
            b.profiles.push(p);
        }
        if b.profiles.is_empty() {
            b.profiles.push(Profile {
                id: guid(),
                name: "Personal".into(),
                icon: "person.fill".into(),
                ..Profile::default()
            });
        }
        let mut unified = false;
        for mut raw in objects(take(&mut saved, "spaces")) {
            if claim(&mut raw, &mut seen).is_none() {
                continue;
            }
            let profile = raw["profile"]
                .as_str()
                .map(key)
                .filter(|id| b.profiles.iter().any(|p| &p.id == id));
            raw["profile"] = json!(profile.unwrap_or_else(|| b.profiles[0].id.clone()));
            text_fields(&mut raw, &["name", "icon", "colorHex", "selected"]);
            let pinned = list(&mut raw, "pinnedItems", "pinned");
            unified |= raw["tabItems"].is_array();
            let tabs = list(&mut raw, "tabItems", "tabs");
            let split = take(&mut raw, "split");
            let Ok(mut space) = serde_json::from_value::<Space>(raw) else {
                continue;
            };
            space.selected = space.selected.as_deref().map(key);
            space.pinned = b.restore_items(pinned, true, &mut seen);
            space.tabs = b.restore_items(tabs, false, &mut seen);
            if let Ok(mut split) = serde_json::from_value::<Split>(split) {
                split.tabs = split.tabs.iter().map(|s| key(s)).collect();
                if split.valid() {
                    space.split = Some(split);
                }
            }
            b.spaces.push(space);
        }
        if let Value::Object(fields) = saved {
            b.window = fields;
        }
        let window = b
            .window
            .get("windowID")
            .and_then(Value::as_str)
            .map(key)
            .unwrap_or_else(guid);
        b.window.insert("windowID".into(), json!(window));
        // Keep the saved order until the host supplies its actual preferences.
        b.settings = json!({"tabs":{"unifiedTabArea":unified}});
        b.ensure_space();
        b.expire_archive();
        // Resolve legacy ownership before a space can be reassigned or deleted.
        for entry in b.closed.iter_mut().chain(&mut b.archived) {
            if entry["profileID"].is_null()
                && let Some(space) = b.spaces.iter().find(|s| entry["spaceID"] == s.id)
            {
                entry["profileID"] = json!(space.profile);
            }
        }
        for i in 0..b.spaces.len() {
            if b.spaces[i].split.is_some() {
                let here: HashSet<_> = b.order(i).into_iter().collect();
                b.spaces[i].split = b.spaces[i]
                    .split
                    .take()
                    .filter(|split| split.tabs.iter().all(|id| here.contains(id)));
            }
        }
        b.settle(false);
        b
    }

    fn restore_tab(
        &mut self,
        mut raw: Value,
        pinned: bool,
        seen: &mut HashSet<String>,
    ) -> Option<String> {
        let id = claim(&mut raw, seen)?;
        if !raw["lastActive"].is_number() {
            raw["lastActive"] = json!(now());
        }
        text_fields(&mut raw, &["title", "customTitle", "favicon", "homeURL"]);
        let mut t: Tab = serde_json::from_value(raw).ok()?;
        if pinned && t.home.is_none() {
            t.home.clone_from(&t.url);
        }
        t.custom_title = t
            .custom_title
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_owned);
        t.check_history();
        self.tabs.insert(id.clone(), t);
        Some(id)
    }

    fn restore_items(
        &mut self,
        items: Vec<Value>,
        pinned: bool,
        seen: &mut HashSet<String>,
    ) -> List {
        let mut list_ids = vec![];
        for mut item in items {
            let mut folder = take(&mut item, "folder");
            let tab = take(&mut item, "tab");
            let id = if folder.is_object() {
                let Some(id) = claim(&mut folder, seen) else {
                    continue;
                };
                text_fields(&mut folder, &["name"]);
                if !folder["open"].is_boolean() {
                    take(&mut folder, "open");
                }
                let children = list(&mut folder, "items", "tabs");
                let Ok(mut f) = serde_json::from_value::<Folder>(folder) else {
                    continue;
                };
                f.items = self.restore_items(children, pinned, seen);
                self.folders.insert(id.clone(), f);
                id
            } else if let Some(id) = self.restore_tab(tab, pinned, seen) {
                id
            } else {
                continue;
            };
            if let Value::Object(fields) = item
                && !fields.is_empty()
            {
                self.wrappers.insert(id.clone(), fields);
            }
            list_ids.push(id);
        }
        list_ids
    }

    fn saved_tab(&self, id: &str, keep_open: bool, keep_history: bool) -> Value {
        let t = &self.tabs[id];
        if keep_open && keep_history {
            return json!(t);
        }
        let mut saved = t.clone();
        if !keep_open {
            saved.return_home();
        }
        if !keep_history {
            saved.clear_history();
        }
        json!(saved)
    }

    fn saved_items(
        &self,
        items: &[String],
        keep_open: bool,
        keep_history: bool,
    ) -> (Vec<Value>, Vec<Value>) {
        let mut rows = Vec::with_capacity(items.len());
        let mut flat = vec![];
        for id in items {
            let mut item = Value::Object(self.wrappers.get(id).cloned().unwrap_or_default());
            if let Some(folder) = self.folders.get(id) {
                let (children, tabs) = self.saved_items(&folder.items, keep_open, keep_history);
                let mut saved = json!(folder);
                flat.extend(tabs.iter().cloned());
                saved["items"] = Value::Array(children);
                saved["tabs"] = Value::Array(tabs);
                item["folder"] = saved;
            } else {
                let t = self.saved_tab(id, keep_open, keep_history);
                flat.push(t.clone());
                item["tab"] = t;
            }
            rows.push(item);
        }
        (rows, flat)
    }

    pub fn snapshot(&self, keep_open: bool, keep_history: bool) -> Value {
        if self.private {
            return Value::Null;
        }
        let mut saved = Value::Object(self.window.clone());
        saved["currentSpace"] = json!(self.current);
        saved["sidebarVisible"] = json!(self.sidebar_visible);
        saved["profiles"] = Value::Array(
            self.profiles
                .iter()
                .map(|p| {
                    let mut profile = json!(p);
                    profile["favorites"] = Value::Array(
                        p.favorites
                            .iter()
                            .map(|id| self.saved_tab(id, keep_open, keep_history))
                            .collect(),
                    );
                    profile
                })
                .collect(),
        );
        saved["spaces"] = Value::Array(
            self.spaces
                .iter()
                .enumerate()
                .map(|(i, s)| {
                    let mut space = json!(s);
                    let (pins, flat) = self.saved_items(&s.pinned, keep_open, keep_history);
                    space["pinnedItems"] = Value::Array(pins);
                    space["pinned"] = Value::Array(flat);
                    let open: List = s
                        .tabs
                        .iter()
                        .filter(|id| {
                            self.folders.contains_key(*id)
                                || (!blank(self.tabs[*id].address())
                                    && (keep_open || self.is_pin(id)))
                        })
                        .cloned()
                        .collect();
                    let nested = open
                        .iter()
                        .any(|id| self.is_pin(id) || self.wrappers.contains_key(id));
                    if nested {
                        let (items, tabs) = self.saved_items(&open, keep_open, keep_history);
                        space["tabItems"] = Value::Array(items);
                        space["tabs"] = Value::Array(tabs);
                    } else {
                        space["tabs"] = Value::Array(
                            open.iter()
                                .map(|id| self.saved_tab(id, keep_open, keep_history))
                                .collect(),
                        );
                    }
                    // Never write a selection or split referring to a discarded page.
                    let kept = |id: &String| {
                        self.profiles[self.profile_index(i)].favorites.contains(id)
                            || self.is_pin(id)
                            || (keep_open && !blank(self.tabs[id].address()))
                            || open.iter().any(|f| self.contains(f, id))
                    };
                    if s.selected.as_ref().is_some_and(|id| !kept(id)) {
                        take(&mut space, "selected");
                    }
                    if s.split
                        .as_ref()
                        .is_some_and(|split| !split.tabs.iter().all(kept))
                    {
                        take(&mut space, "split");
                    }
                    space
                })
                .collect(),
        );
        if !keep_open {
            take(&mut saved, "windows");
        }
        if keep_history {
            saved["closedTabs"] = json!(self.closed);
            saved["archivedTabs"] = json!(self.archived);
        } else {
            saved["closedTabs"] = json!([]);
            saved["archivedTabs"] = json!([]);
            take(&mut saved, "closedWindows");
            if let Some(windows) = saved.get_mut("windows").and_then(Value::as_array_mut) {
                for other in windows {
                    *other = Self::restore(other.take()).snapshot(true, false);
                }
            }
        }
        saved
    }
}

impl Browser {
    /// A parked session outlives its controllers, including their history IDs.
    pub fn park(&mut self, placement: Option<String>) {
        if let Some(placement) = placement {
            self.window
                .insert("windowPlacement".into(), json!(placement));
        }
        for tab in self.tabs.values_mut() {
            tab.page = Page {
                muted: tab.page.muted,
                opener: tab.page.opener.take(),
                ..Page::default()
            };
        }
    }

    /// Open windows recorded beside the main one, in the order they were saved.
    pub fn take_windows(&mut self) -> Vec<Self> {
        let saved = self.window.remove("windows").unwrap_or_default();
        objects(saved)
            .into_iter()
            .map(|s| self.restore_window(s))
            .collect()
    }

    fn restore_window(&self, mut saved: Value) -> Self {
        // A secondary window can create profiles of its own. Only pre-profile
        // snapshots need to inherit the main window's default identity.
        if array(&saved["profiles"]).is_empty() {
            saved["profiles"] = json!([{"id":self.profiles[0].id, "favorites":saved["favorites"]}]);
        }
        let mut other = Self::restore(saved);
        other.settings.clone_from(&self.settings);
        other.apply_area();
        for local in &mut other.profiles {
            if let Some(p) = self.profiles.iter().find(|p| p.id == local.id) {
                local.name.clone_from(&p.name);
                local.icon.clone_from(&p.icon);
            }
        }
        other.settle(false);
        other
    }

    /// Only a non-private secondary window with pages can enter the history.
    pub fn remember_window(&mut self, other: &Self) -> bool {
        if self.private
            || other.private
            || self.window["windowID"] == other.window["windowID"]
            || !other.tabs.values().any(|t| !blank(t.address()))
        {
            return false;
        }
        let mut list = objects(self.window.remove("closedWindows").unwrap_or_default());
        let mut saved = other.snapshot(true, true);
        take(&mut saved, "closedWindows");
        take(&mut saved, "windows");
        list.insert(0, saved);
        list.truncate(10);
        self.window
            .insert("closedWindows".into(), Value::Array(list));
        true
    }

    pub fn reopen_window(&mut self) -> Option<Self> {
        let windows = self.window.get_mut("closedWindows")?.as_array_mut()?;
        let i = windows.iter().position(Value::is_object)?;
        let saved = windows.remove(i);
        Some(self.restore_window(saved))
    }

    /// Move a tab group without recording a close. The caller releases source
    /// web views and recreates them in this window with its profile's cookies.
    pub fn receive(&mut self, from: &mut Self, ids: &[String], args: &Value) -> bool {
        if self.private || from.private {
            return false;
        }
        let mut target = Place::root(Section::Tabs(self.current));
        if let Some(id) = args["folder"].as_str().map(key) {
            let Some(folder) = self.locate(&id).filter(|_| self.folders.contains_key(&id)) else {
                return false;
            };
            target.section = folder.section;
            target.parent = Some(id);
        } else {
            target.section = match args["section"].as_str() {
                Some("favorites") => Section::Favorites(self.profile_index(self.current)),
                Some("pinned") if !self.unified() => Section::Pinned(self.current),
                _ => Section::Tabs(self.current),
            };
        }
        target.at =
            (args["index"].as_u64().unwrap_or(u64::MAX) as usize).min(self.list(&target).len());
        let mut first = None;
        for id in ids {
            if self.tabs.contains_key(id) || self.folders.contains_key(id) {
                continue;
            }
            let Some(mut tab) = from.tabs.get(id).cloned() else {
                continue;
            };
            let wrapper = from.wrappers.get(id).cloned();
            if !from.close(id, true, false, false) {
                continue;
            }
            tab.page = Page::default();
            tab.set_home(if matches!(target.section, Section::Tabs(_)) {
                None
            } else {
                tab.url.clone()
            });
            if let Some(fields) = wrapper {
                self.wrappers.insert(id.clone(), fields);
            }
            self.tabs.insert(id.clone(), tab);
            self.insert(&target, id.clone());
            first.get_or_insert(id);
            target.at += 1;
        }
        first.is_some_and(|id| self.select(id))
    }
}
