//! The sidebar protocol in core/Sources/Tuff/Host/SyncHandlers.swift.
use super::*;

#[derive(Default)]
struct Membership {
    spaces: HashSet<String>,
    pinned: HashSet<String>,
    open: HashSet<String>,
}

impl Membership {
    fn of(state: &Value) -> Self {
        fn collect(list: &Value, into: &mut HashSet<String>) {
            for t in array(list) {
                if let Some(id) = t["id"].as_str() {
                    into.insert(key(id));
                }
                collect(&t["items"], into);
            }
        }
        let mut out = Self::default();
        for profile in array(&state["profiles"]) {
            collect(&profile["favorites"], &mut out.pinned);
        }
        for space in array(&state["spaces"]) {
            if let Some(id) = space["id"].as_str() {
                out.spaces.insert(key(id));
            }
            collect(&space["pinned"], &mut out.pinned);
            collect(&space["tabs"], &mut out.open);
        }
        out
    }

    fn contains(&self, id: &str) -> bool {
        self.pinned.contains(id) || self.open.contains(id)
    }
}

fn claim(value: &Value, seen: &mut HashSet<String>) -> Option<String> {
    let id = key(&text(&value["id"])?);
    seen.insert(id.clone()).then_some(id)
}

impl Browser {
    fn describe(&self, id: &str) -> Value {
        if let Some(f) = self.folders.get(id) {
            let children: Vec<_> = f.items.iter().map(|t| self.describe(t)).collect();
            let mut value = json!({"id":id,"name":f.name,"items":children});
            for k in ["color", "icon"] {
                if let Some(v) = f.extra.get(k) {
                    value[k] = v.clone();
                }
            }
            return value;
        }
        let tab = &self.tabs[id];
        let mut value = json!({"id":id,"title":tab.title,"url":tab.home.as_deref().unwrap_or_else(||tab.address())});
        if let Some(custom) = &tab.custom_title {
            value["customTitle"] = json!(custom);
        }
        value
    }

    pub fn sidebar(&self, applied: i64) -> Value {
        if self.private {
            return Value::Null;
        }
        let profiles: Vec<_> = self
            .profiles
            .iter()
            .map(|p| {
                let favorites: Vec<_> = p.favorites.iter().map(|id| self.describe(id)).collect();
                json!({"id":p.id,"name":p.name,"icon":p.icon,"favorites":favorites})
            })
            .collect();
        let spaces: Vec<_> = self
            .spaces
            .iter()
            .map(|s| {
                let pinned: Vec<_> = s
                    .pinned
                    .iter()
                    .chain(s.tabs.iter().filter(|t| self.is_pin(t)))
                    .map(|id| self.describe(id))
                    .collect();
                let tabs: Vec<_> = s
                    .tabs
                    .iter()
                    .filter(|id| !self.is_pin(id) && self.tabs[*id].web())
                    .map(|id| self.describe(id))
                    .collect();
                json!({
                    "id":s.id,"name":s.name,"icon":s.icon,"color":s.color_hex,
                    "profile":s.profile,"pinned":pinned,"tabs":tabs
                })
            })
            .collect();
        let last_used: Fields = self
            .tabs
            .values()
            .filter(|t| t.page.awake || t.home.is_none())
            .map(|t| (t.id.clone(), json!(t.last_active + APPLE_EPOCH)))
            .collect();
        json!({"applied":applied,"profiles":profiles,"spaces":spaces,"lastUsed":last_used})
    }

    fn sync_item(
        &mut self,
        v: &Value,
        pinned: bool,
        allow_folder: bool,
        icons: &Value,
        seen: &mut HashSet<String>,
    ) -> Option<String> {
        let id = claim(v, seen)?;
        if let Some(children) = v["items"].as_array() {
            if !allow_folder || self.tabs.contains_key(&id) {
                return None;
            }
            let mut f = self.folders.remove(&id).unwrap_or_else(|| Folder {
                id: id.clone(),
                ..Folder::default()
            });
            if let Some(name) = text(&v["name"]) {
                f.name = name;
            }
            for k in ["icon", "color"] {
                f.extra.remove(k);
                if let Some(value) = text(&v[k]) {
                    f.extra.insert(k.into(), json!(value));
                }
            }
            f.items = children
                .iter()
                .map(|v| self.sync_item(v, true, true, icons, seen))
                .collect::<Option<_>>()?;
            self.folders.insert(id.clone(), f);
        } else {
            if self.folders.contains_key(&id) {
                return None;
            }
            let url = text(&v["url"]);
            let tab = self.tabs.entry(id.clone()).or_insert_with(|| Tab {
                id: id.clone(),
                title: text(&v["title"]).unwrap_or_default(),
                favicon: text(&icons[&id]),
                ..Tab::new(url.clone())
            });
            if !pinned {
                tab.set_home(None);
            } else if url.is_some() && tab.home != url {
                if !tab.page.awake || tab.home == tab.url {
                    tab.url.clone_from(&url);
                }
                tab.set_home(url);
            }
            tab.custom_title = text(&v["customTitle"]);
        }
        Some(id)
    }

    /// Apply a complete plan atomically. An empty or invalid plan still needs
    /// acknowledging so the core accepts the next local sidebar update.
    pub fn apply_sync(&mut self, plan: &Value) -> i64 {
        let revision = plan["revision"].as_i64().unwrap_or_default();
        if self.private || array(&plan["profiles"]).is_empty() || array(&plan["spaces"]).is_empty()
        {
            return revision;
        }
        let mut next = self.clone();
        if next.merge(self, plan).is_some() {
            *self = next;
        }
        revision
    }

    fn merge(&mut self, old: &Self, plan: &Value) -> Option<()> {
        let before = plan["before"]
            .is_object()
            .then(|| Membership::of(&plan["before"]));
        let planned = Membership::of(plan);
        let with_tabs = plan["includesTabs"] == true;
        let icons = &plan["icons"];
        let mut seen = HashSet::new();
        let new_pin = |id: &str| {
            before
                .as_ref()
                .is_some_and(|was| !was.pinned.contains(id) && !planned.pinned.contains(id))
        };
        let fresh = |id: &str| {
            before
                .as_ref()
                .is_some_and(|was| !was.contains(id) && !planned.contains(id))
        };
        let mut kept_pins = HashSet::new();
        let mut profiles = vec![];
        for v in array(&plan["profiles"]) {
            let id = claim(v, &mut seen)?;
            let mut profile = old
                .profiles
                .iter()
                .find(|p| p.id == id)
                .cloned()
                .unwrap_or_else(|| Profile {
                    id,
                    ..Profile::default()
                });
            if let Some(name) = text(&v["name"]) {
                profile.name = name;
            }
            if let Some(icon) = text(&v["icon"]) {
                profile.icon = icon;
            }
            let mut favorites: List = array(&v["favorites"])
                .iter()
                .map(|v| self.sync_item(v, true, false, icons, &mut seen))
                .collect::<Option<_>>()?;
            for t in profile.favorites.iter().filter(|t| new_pin(t)) {
                favorites.push(t.clone());
                kept_pins.insert(t.clone());
            }
            profile.favorites = favorites;
            profiles.push(profile);
        }
        for p in &old.profiles {
            if !profiles.iter().any(|other| other.id == p.id) {
                let mut local = p.clone();
                local.favorites.retain(|id| !planned.contains(id));
                profiles.push(local);
            }
        }
        let mut spaces = vec![];
        for v in array(&plan["spaces"]) {
            let id = claim(v, &mut seen)?;
            let mut s = old
                .spaces
                .iter()
                .find(|s| s.id == id)
                .cloned()
                .unwrap_or_else(|| Space {
                    id,
                    ..Space::default()
                });
            let profile = key(v["profile"].as_str()?);
            if !profiles.iter().any(|p| p.id == profile) {
                return None;
            }
            s.profile = profile;
            if let Some(name) = text(&v["name"]) {
                s.name = name;
            }
            if let Some(color) = text(&v["color"]) {
                s.color_hex = color;
            }
            if let Some(icon) = text(&v["icon"]) {
                s.icon = icon;
            }
            s.pinned = array(&v["pinned"])
                .iter()
                .map(|v| self.sync_item(v, true, true, icons, &mut seen))
                .collect::<Option<_>>()?;
            // Blank tabs and internal pages never went to sync. Neither did a
            // tab opened after the core took the snapshot in plan.before.
            s.tabs.retain(|id| {
                !old.is_pin(id)
                    && !planned.pinned.contains(id)
                    && (!with_tabs
                        || fresh(id)
                        || (!old.tabs[id].web() && !planned.open.contains(id)))
            });
            spaces.push(s);
        }
        // A space created locally since the core's snapshot was never
        // considered for deletion. Keep its position and profile.
        if let Some(before) = &before {
            for (at, s) in old.spaces.iter().enumerate() {
                if before.spaces.contains(&s.id) || planned.spaces.contains(&s.id) {
                    continue;
                }
                let mut local = s.clone();
                local.pinned.clear();
                local.tabs.retain(|id| {
                    !old.is_pin(id)
                        && !planned.pinned.contains(id)
                        && !(with_tabs && planned.open.contains(id))
                });
                spaces.insert(at.min(spaces.len()), local);
            }
        }
        // Walk parents first after all remote folders have been rebuilt.
        // A new folder can contain both local additions and tabs already
        // placed by sync. Only append the former, once, in sidebar order.
        if before.is_some() {
            for space in &mut spaces {
                let Some(previous) = old.spaces.iter().find(|s| s.id == space.id) else {
                    continue;
                };
                let roots: List = previous
                    .pinned
                    .iter()
                    .chain(previous.tabs.iter().filter(|t| old.is_pin(t)))
                    .cloned()
                    .collect();
                old.walk(&roots, None, &mut |id, parent| {
                    if !new_pin(id) {
                        return;
                    }
                    if let Some(folder) = self.folders.get_mut(id) {
                        folder.items.clear();
                    }
                    if let Some(folder) = parent
                        .filter(|p| planned.pinned.contains(*p) || kept_pins.contains(*p))
                        .and_then(|p| self.folders.get_mut(p))
                    {
                        folder.items.push(id.to_owned());
                    } else {
                        space.pinned.push(id.to_owned());
                    }
                    kept_pins.insert(id.to_owned());
                });
            }
        }
        if with_tabs {
            for v in array(&plan["spaces"]) {
                let id = key(v["id"].as_str()?);
                let space = spaces.iter_mut().find(|s| s.id == id)?;
                for t in array(&v["tabs"]) {
                    if kept_pins.contains(&key(t["id"].as_str()?)) {
                        continue;
                    }
                    space
                        .tabs
                        .push(self.sync_item(t, false, false, icons, &mut seen)?);
                }
            }
        }
        for s in &old.spaces {
            if !spaces.iter().any(|other| other.id == s.id) {
                spaces[0].tabs.extend(
                    s.tabs
                        .iter()
                        .filter(|id| {
                            !old.is_pin(id)
                                && !planned.pinned.contains(*id)
                                && !(with_tabs && planned.open.contains(*id))
                        })
                        .cloned(),
                );
            }
        }
        self.profiles = profiles;
        self.spaces = spaces;
        self.current = self.space_index(&old.space().id).unwrap_or(0);
        self.apply_area();
        self.settle(false);
        self.marked.clear();
        let old_profiles = old.owners();
        for (id, profile) in self.owners() {
            if old_profiles.get(&id).is_some_and(|p| *p != profile) {
                self.tabs.get_mut(&id)?.page = Page::default();
            }
        }
        Some(())
    }

    pub(super) fn owners(&self) -> HashMap<String, String> {
        let mut owners = HashMap::new();
        for p in &self.profiles {
            for t in &p.favorites {
                owners.insert(t.clone(), p.id.clone());
            }
        }
        for s in &self.spaces {
            for t in self.flat(&s.pinned).into_iter().chain(self.flat(&s.tabs)) {
                owners.insert(t, s.profile.clone());
            }
        }
        owners
    }
}
