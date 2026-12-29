//! The shared core reads the source browser. Only its layout and open pages
//! belong in the browser model; cookies and other stores stay with the host.
use super::*;
use sidebar::unique_name;

impl Browser {
    fn imported_item(&mut self, item: &Value, pinned: bool) -> Option<String> {
        if let Some(items) = item["items"].as_array() {
            let mut folder = Folder {
                id: guid(),
                name: text(&item["name"]).unwrap_or_else(|| "New Folder".into()),
                open: item["isOpen"].as_bool().unwrap_or(true),
                items: items
                    .iter()
                    .filter_map(|i| self.imported_item(i, true))
                    .collect(),
                ..Folder::default()
            };
            for k in ["color", "icon"] {
                if let Some(v) = text(&item[k]) {
                    folder.extra.insert(k.into(), json!(v));
                }
            }
            let id = folder.id.clone();
            self.folders.insert(id.clone(), folder);
            return Some(id);
        }
        let mut tab = Tab::new(Some(text(&item["url"])?));
        tab.title = text(&item["title"]).unwrap_or_default();
        if pinned {
            tab.home.clone_from(&tab.url);
        }
        let id = tab.id.clone();
        self.tabs.insert(id.clone(), tab);
        Some(id)
    }

    fn fresh_tabs(&mut self, list: &Value, pinned: bool, present: &mut HashSet<String>) -> List {
        array(list)
            .iter()
            .filter_map(|v| {
                let url = text(&v["url"])?;
                if !present.insert(duplicate_key(&url)) || v["items"].is_array() {
                    return None;
                }
                self.imported_item(v, pinned)
            })
            .collect()
    }

    fn import_space(&mut self, profile: &str, name: &str, color: Option<String>) -> usize {
        let name = unique_name(name, self.spaces.iter().map(|s| s.name.as_str()));
        let mut space = self.fresh_space(name, profile.to_owned());
        if let Some(color) = color {
            space.color_hex = color;
        }
        self.spaces.push(space);
        self.spaces.len() - 1
    }

    /// Returns the additional counters for import.summary, or None if the
    /// destination profile was removed while the core was reading the source.
    pub fn import(&mut self, profile: &str, read: &Value) -> Option<Value> {
        if self.private {
            return None;
        }
        let profile = key(profile);
        let p = self.profiles.iter().position(|p| p.id == profile)?;
        let mut counts = json!({});
        let layout = &read["layout"];
        if layout.is_object() {
            let mut pinned = 0;
            let initial = self.spaces.len();
            for v in array(&layout["spaces"]).iter().filter(|v| v.is_object()) {
                let name = text(&v["name"]).unwrap_or_else(|| "Imported".into());
                let at = self.import_space(&profile, &name, text(&v["color"]));
                let items: List = array(&v["pinned"])
                    .iter()
                    .filter_map(|t| self.imported_item(t, true))
                    .collect();
                pinned += self.flat(&items).len();
                self.spaces[at].pinned = items;
            }
            let mut present = self.profiles[p]
                .favorites
                .iter()
                .map(|id| duplicate_key(self.tabs[id].address()))
                .collect();
            let favorites = self.fresh_tabs(&layout["favorites"], true, &mut present);
            counts["spaces"] = json!(self.spaces.len() - initial);
            counts["pinnedTabs"] = json!(pinned);
            counts["favorites"] = json!(favorites.len());
            self.profiles[p].favorites.extend(favorites);
        }
        let open = &read["open"];
        if ["pinned", "tabs", "groups"]
            .iter()
            .any(|k| !array(&open[k]).is_empty())
        {
            let i = if self.space().profile == profile {
                self.current
            } else if let Some(i) = self.spaces.iter().position(|s| s.profile == profile) {
                i
            } else {
                self.import_space(&profile, &self.profiles[p].name.clone(), None)
            };
            let s = &self.spaces[i];
            let mut present = self
                .flat(&s.pinned)
                .into_iter()
                .chain(self.flat(&s.tabs))
                .map(|id| duplicate_key(self.tabs[&id].address()))
                .collect();
            let pins = self.fresh_tabs(&open["pinned"], true, &mut present);
            let mut total = pins.len();
            let mut groups = 0;
            self.spaces[i].pinned.extend(pins);
            for group in array(&open["groups"]) {
                let fresh = self.fresh_tabs(&group["tabs"], true, &mut present);
                if fresh.is_empty() {
                    continue;
                }
                total += fresh.len();
                let name = text(&group["name"]).unwrap_or_else(|| "Tab Group".into());
                let s = &self.spaces[i];
                let existing = s.pinned.iter().chain(&s.tabs).find(|id| {
                    self.folders
                        .get(*id)
                        .is_some_and(|f| f.name.eq_ignore_ascii_case(&name))
                });
                if let Some(id) = existing {
                    self.folders.get_mut(id)?.items.extend(fresh);
                } else {
                    let mut f = Folder {
                        id: guid(),
                        name,
                        open: group["isOpen"].as_bool().unwrap_or(true),
                        items: fresh,
                        ..Folder::default()
                    };
                    if let Some(color) = text(&group["color"]) {
                        f.extra.insert("color".into(), json!(color));
                    }
                    self.spaces[i].pinned.push(f.id.clone());
                    self.folders.insert(f.id.clone(), f);
                    groups += 1;
                }
            }
            let loose = self.fresh_tabs(&open["tabs"], false, &mut present);
            counts["openTabs"] = json!(total + loose.len());
            counts["tabGroups"] = json!(groups);
            let tabs = &mut self.spaces[i].tabs;
            let at = if self.settings["tabs"]["newTabPosition"] == "bottom" {
                tabs.len()
            } else {
                0
            };
            tabs.splice(at..at, loose);
        }
        self.apply_area();
        Some(counts)
    }
}
