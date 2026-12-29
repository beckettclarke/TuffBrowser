use super::*;

const COLORS: &[&str] = &[
    "#0E1A1C", "#111827", "#1C1329", "#26140F", "#0F2417", "#1A1A1D", "#2A1020", "#0B2233",
    "#1F2A44", "#2D2416", "#163028", "#2E1A3A", "#3E5266", "#4E6151", "#6B4E71", "#8A5A44",
    "#3F6663", "#76705F", "#E9E1D2", "#D3E4F0", "#F1D9DC", "#DDEBD8", "#E6DDF3", "#F3E7C9",
];
const ICONS: &[&str] = &[
    "bookmark.fill",
    "flask.fill",
    "book.fill",
    "house.fill",
    "briefcase.fill",
    "gamecontroller.fill",
    "music.note",
    "star.fill",
    "heart.fill",
    "graduationcap.fill",
    "cart.fill",
    "paintbrush.fill",
    "hammer.fill",
    "globe",
    "leaf.fill",
    "moon.fill",
    "bolt.fill",
    "film.fill",
    "terminal.fill",
    "airplane",
    "camera.fill",
    "cup.and.saucer.fill",
    "dumbbell.fill",
    "sparkles",
];

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Section {
    Favorites(usize),
    Pinned(usize),
    Tabs(usize),
}

#[derive(Clone)]
pub(super) struct Place {
    pub section: Section,
    pub parent: Option<String>,
    pub at: usize,
}

impl Place {
    pub fn root(section: Section) -> Self {
        Self {
            section,
            parent: None,
            at: usize::MAX,
        }
    }
}

impl Browser {
    pub(super) fn fresh_space(&self, name: String, profile: String) -> Space {
        let color = COLORS
            .iter()
            .find(|c| !self.spaces.iter().any(|s| s.color_hex == **c))
            .unwrap_or(&COLORS[0]);
        let icon = ICONS
            .iter()
            .find(|c| !self.spaces.iter().any(|s| s.icon == **c))
            .unwrap_or(&ICONS[0]);
        Space {
            id: guid(),
            name,
            profile,
            icon: icon.to_string(),
            color_hex: color.to_string(),
            ..Space::default()
        }
    }

    pub(super) fn ensure_space(&mut self) {
        if self.profiles.is_empty() {
            self.profiles.push(Profile {
                id: guid(),
                name: if self.private {
                    "Incognito"
                } else {
                    "Personal"
                }
                .into(),
                icon: if self.private {
                    "eyeglasses"
                } else {
                    "person.fill"
                }
                .into(),
                ..Profile::default()
            });
        }
        if self.spaces.is_empty() {
            let mut home = self.fresh_space("Home".into(), self.profiles[0].id.clone());
            if self.private {
                home.name = "Incognito".into();
                home.icon = "eyeglasses".into();
                home.color_hex = "#1A1A1D".into();
            }
            self.spaces.push(home);
        }
        self.current = self.current.min(self.spaces.len() - 1);
    }

    pub(super) fn owner(&self, section: Section) -> Option<usize> {
        match section {
            Section::Tabs(i) | Section::Pinned(i) => Some(i),
            Section::Favorites(p) if self.profile_index(self.current) == p => Some(self.current),
            Section::Favorites(p) => self
                .spaces
                .iter()
                .position(|s| s.profile == self.profiles[p].id),
        }
    }

    pub(super) fn list(&self, place: &Place) -> &List {
        if let Some(parent) = &place.parent {
            return &self.folders[parent].items;
        }
        match place.section {
            Section::Tabs(i) => &self.spaces[i].tabs,
            Section::Pinned(i) => &self.spaces[i].pinned,
            Section::Favorites(i) => &self.profiles[i].favorites,
        }
    }

    pub(super) fn list_mut(&mut self, place: &Place) -> &mut List {
        if let Some(parent) = &place.parent {
            return &mut self.folders.get_mut(parent).unwrap().items;
        }
        match place.section {
            Section::Tabs(i) => &mut self.spaces[i].tabs,
            Section::Pinned(i) => &mut self.spaces[i].pinned,
            Section::Favorites(i) => &mut self.profiles[i].favorites,
        }
    }

    pub(super) fn insert(&mut self, p: &Place, id: String) {
        let list = self.list_mut(p);
        list.insert(p.at.min(list.len()), id);
    }

    fn find(&self, id: &str, mut place: Place) -> Option<Place> {
        let list = self.list(&place);
        if let Some(at) = list.iter().position(|t| t == id) {
            place.at = at;
            return Some(place);
        }
        for parent in list.iter().filter(|t| self.folders.contains_key(*t)) {
            let nested = Place {
                parent: Some(parent.clone()),
                ..place
            };
            if let Some(p) = self.find(id, nested) {
                return Some(p);
            }
        }
        None
    }

    pub(super) fn locate(&self, id: &str) -> Option<Place> {
        (0..self.profiles.len())
            .map(Section::Favorites)
            .chain((0..self.spaces.len()).flat_map(|i| [Section::Pinned(i), Section::Tabs(i)]))
            .find_map(|section| self.find(id, Place::root(section)))
    }

    pub(super) fn contains(&self, root: &str, id: &str) -> bool {
        root == id
            || self
                .folders
                .get(root)
                .is_some_and(|f| f.items.iter().any(|c| self.contains(c, id)))
    }

    pub(super) fn top_index(&self, space: usize, id: &str) -> usize {
        self.spaces[space]
            .tabs
            .iter()
            .position(|t| self.contains(t, id))
            .unwrap_or_default()
    }

    pub(super) fn flat(&self, list: &[String]) -> List {
        let mut tabs = vec![];
        self.walk(list, None, &mut |id, _| {
            if self.tabs.contains_key(id) {
                tabs.push(id.to_owned());
            }
        });
        tabs
    }

    pub(super) fn walk(
        &self,
        list: &[String],
        parent: Option<&str>,
        visit: &mut impl FnMut(&str, Option<&str>),
    ) {
        for id in list {
            visit(id, parent);
            if let Some(folder) = self.folders.get(id) {
                self.walk(&folder.items, Some(id), visit);
            }
        }
    }

    pub(super) fn order(&self, i: usize) -> List {
        let mut ids = self.profiles[self.profile_index(i)].favorites.clone();
        ids.extend(self.flat(&self.spaces[i].pinned));
        ids.extend(self.flat(&self.spaces[i].tabs));
        ids
    }

    pub(super) fn is_pin(&self, id: &str) -> bool {
        self.folders.contains_key(id) || self.tabs.get(id).is_some_and(|t| t.home.is_some())
    }

    pub(super) fn give_home(&mut self, id: &str) {
        for id in self.flat(&[id.to_owned()]) {
            if let Some(t) = self.tabs.get_mut(&id).filter(|t| t.home.is_none()) {
                t.home.clone_from(&t.url);
            }
        }
    }

    pub(super) fn apply_area(&mut self) {
        let unified = self.unified();
        for i in 0..self.spaces.len() {
            if unified {
                let space = &mut self.spaces[i];
                space.pinned.append(&mut space.tabs);
                std::mem::swap(&mut space.pinned, &mut space.tabs);
            } else {
                let open = std::mem::take(&mut self.spaces[i].tabs);
                for id in open {
                    if self.is_pin(&id) {
                        self.give_home(&id);
                        self.spaces[i].pinned.push(id);
                    } else {
                        self.spaces[i].tabs.push(id);
                    }
                }
            }
        }
    }

    // Reconcile references after moving/removing whole subtrees or receiving a sync plan.
    pub(super) fn settle(&mut self, choose_neighbour: bool) {
        let mut live = HashSet::new();
        for p in &self.profiles {
            live.extend(p.favorites.iter().cloned());
        }
        for i in 0..self.spaces.len() {
            let space = &self.spaces[i];
            let mut here: HashSet<_> = self.profiles[self.profile_index(i)]
                .favorites
                .iter()
                .cloned()
                .collect();
            for list in [&space.pinned, &space.tabs] {
                self.walk(list, None, &mut |id, _| {
                    live.insert(id.to_owned());
                    if self.tabs.contains_key(id) {
                        here.insert(id.to_owned());
                    }
                });
            }
            self.spaces[i].prune_split(|id| here.contains(id));
            if let Some(id) = self.spaces[i]
                .selected
                .as_ref()
                .filter(|id| !here.contains(*id))
            {
                self.spaces[i].selected = if choose_neighbour {
                    self.neighbour(id, i)
                } else {
                    None
                };
            }
        }
        self.tabs.retain(|id, _| live.contains(id));
        self.folders.retain(|id, _| live.contains(id));
        self.wrappers.retain(|id, _| live.contains(id));
        self.marked.retain(|id| live.contains(id));
    }

    // A layout change can remove a whole subtree or require a fresh controller
    // for another profile. Only stage the change when there are live edits.
    pub fn change_layout<'a>(
        &mut self,
        cmd: &str,
        args: &Value,
        edited: impl Iterator<Item = &'a str>,
    ) -> Result<(), String> {
        let mut edited = edited.peekable();
        let mut staged = edited.peek().is_some().then(|| self.clone());
        if !staged.as_mut().unwrap_or(self).action(cmd, args) {
            return Err("This change couldn’t be made.".into());
        }
        if let Some(next) = staged {
            let before = self.owners();
            let after = next.owners();
            if edited.any(|id| {
                before.get(id) != after.get(id)
                    || self.tabs.get(id).map(Tab::address) != next.tabs.get(id).map(Tab::address)
            }) {
                return Err(
                    "Save or close the files with unsaved edits before making this change.".into(),
                );
            }
            *self = next;
        }
        Ok(())
    }

    fn set_profile(&mut self, space: usize, profile: &str) {
        if self.spaces[space].profile == profile {
            return;
        }
        let old = self.profile_index(space);
        if self.spaces[space]
            .selected
            .as_ref()
            .is_some_and(|t| self.profiles[old].favorites.contains(t))
        {
            self.spaces[space].selected = self.flat(&self.spaces[space].tabs).first().cloned();
        }
        for t in self
            .flat(&self.spaces[space].pinned)
            .into_iter()
            .chain(self.flat(&self.spaces[space].tabs))
        {
            if let Some(tab) = self.tabs.get_mut(&t) {
                tab.page = Page::default();
            }
        }
        self.spaces[space].profile = profile.into();
    }

    pub(super) fn manage(&mut self, cmd: &str, id: Option<&str>, args: &Value) -> bool {
        let name = text(&args["name"]);
        let icon = text(&args["icon"]);
        let color = text(&args["color"]).or_else(|| text(&args["colorHex"]));
        // Settings adds the requesting page's profile to every call. Only the
        // explicit picker value may reassign an existing space.
        let profile = match cmd {
            "spaces.update" => args["profileId"].as_str(),
            "newSpace" | "spaces.add" => args["profileId"]
                .as_str()
                .or_else(|| args["profile"].as_str()),
            _ => None,
        }
        .map(key);
        if profile
            .as_ref()
            .is_some_and(|id| !self.profiles.iter().any(|p| &p.id == id))
        {
            return false;
        }
        match cmd {
            "newProfile" | "profiles.add" => {
                if self.private {
                    return false;
                }
                let p = Profile {
                    id: guid(),
                    name: name.unwrap_or_else(|| "New Profile".into()),
                    icon: icon.unwrap_or_else(|| "person.fill".into()),
                    ..Profile::default()
                };
                self.profiles.push(p);
            }
            "profiles.rename" => {
                let Some(p) = self.profiles.iter_mut().find(|p| Some(p.id.as_str()) == id) else {
                    return false;
                };
                if let Some(name) = name {
                    p.name = name;
                }
                if let Some(icon) = icon {
                    p.icon = icon;
                }
            }
            "deleteProfile" | "profiles.remove" => {
                let Some(id) = id.filter(|id| self.profiles.iter().any(|p| p.id == *id)) else {
                    return false;
                };
                let Some(other) = self
                    .profiles
                    .iter()
                    .find(|p| p.id != id)
                    .map(|p| p.id.clone())
                else {
                    return false;
                };
                self.forget(id, Some(&other));
                for i in 0..self.spaces.len() {
                    if self.spaces[i].profile == id {
                        self.set_profile(i, &other);
                    }
                }
                self.profiles.retain(|p| p.id != id);
                self.settle(false);
            }
            "setProfile" => {
                let Some(id) = id.filter(|id| self.profiles.iter().any(|p| p.id == *id)) else {
                    return false;
                };
                self.set_profile(self.current, id);
                self.settle(false);
            }
            "newSpace" | "spaces.add" => {
                let mut space = self.fresh_space(
                    name.unwrap_or_else(|| format!("Space {}", self.spaces.len() + 1)),
                    profile.unwrap_or_else(|| self.profile()),
                );
                if let Some(icon) = icon {
                    space.icon = icon;
                }
                if let Some(color) = color {
                    space.color_hex = color;
                }
                self.spaces.insert(self.current + 1, space);
                self.switch(self.current + 1);
            }
            _ => {
                let Some(i) = id.and_then(|id| self.space_index(id)) else {
                    return false;
                };
                let shown = self.space().id.clone();
                if matches!(cmd, "deleteSpace" | "spaces.remove") {
                    if self.spaces.len() < 2 {
                        return false;
                    }
                    self.spaces.remove(i);
                } else {
                    if let Some(profile) = profile {
                        self.set_profile(i, &profile);
                    }
                    if let Some(name) = name {
                        self.spaces[i].name = name;
                    }
                    if let Some(icon) = icon {
                        self.spaces[i].icon = icon;
                    }
                    if let Some(color) = color {
                        self.spaces[i].color_hex = color;
                    }
                    if let Some(to) = args["index"].as_u64() {
                        let moved = self.spaces.remove(i);
                        self.spaces
                            .insert((to as usize).min(self.spaces.len()), moved);
                    }
                }
                self.current = self
                    .space_index(&shown)
                    .unwrap_or(i.min(self.spaces.len() - 1));
                self.settle(false);
            }
        }
        true
    }

    pub(super) fn click(&mut self, id: &str, args: &Value) -> bool {
        if args["ctrl"] != true && args["shift"] != true {
            return self.select(id);
        }
        let all = self.order(self.current);
        let Some(at) = all.iter().position(|t| t == id) else {
            return false;
        };
        if args["ctrl"] == true {
            if self.marked.is_empty() {
                self.marked.extend(self.selected());
            }
            if !self.marked.remove(id) {
                self.marked.insert(id.into());
            }
            self.anchor = Some(id.into());
        } else {
            let from = self
                .anchor
                .as_ref()
                .or(self.space().selected.as_ref())
                .and_then(|t| all.iter().position(|a| a == t))
                .unwrap_or(at);
            self.marked = all[at.min(from)..=at.max(from)].iter().cloned().collect();
        }
        true
    }

    pub(super) fn together(&self, id: &str) -> List {
        if self.marked.len() > 1 && self.marked.contains(id) {
            self.order(self.current)
                .into_iter()
                .filter(|t| self.marked.contains(t))
                .collect()
        } else if self.tabs.contains_key(id) {
            vec![id.into()]
        } else {
            vec![]
        }
    }

    fn destination(&self, cmd: &str, id: &str, args: &Value) -> Option<Place> {
        let old = self.locate(id)?;
        let space = if let Some(space) = args["space"].as_str() {
            self.space_index(&key(space))?
        } else {
            self.owner(old.section)?
        };
        let favorite = Section::Favorites(self.profile_index(space));
        let pinned = if self.unified() {
            Section::Tabs(space)
        } else {
            Section::Pinned(space)
        };
        let mut to = Place::root(match old.section {
            Section::Favorites(_) if args["space"].is_null() => favorite,
            Section::Pinned(_) => pinned,
            _ => Section::Tabs(space),
        });
        match cmd {
            "pin" | "favorite" => {
                if !self.tabs.contains_key(id) {
                    return None;
                }
                if cmd == "favorite" || (self.unified() && old.section != favorite) {
                    to.section = favorite;
                } else if !self.unified() && matches!(old.section, Section::Tabs(_)) {
                    to.section = pinned;
                } else {
                    to.section = Section::Tabs(space);
                    to.at = 0;
                }
            }
            "takeOut" => {
                to = self.locate(&old.parent?)?;
                to.at += 1;
            }
            _ => {
                if let Some(parent) = args["folder"].as_str().map(key) {
                    if !self.folders.contains_key(&parent) {
                        return None;
                    }
                    to.section = self.locate(&parent)?.section;
                    to.parent = Some(parent);
                } else if let Some(before) = args["before"].as_str().map(key) {
                    to = self.locate(&before)?;
                } else if let Some(section) = args["section"].as_str() {
                    to.section = match section {
                        "favorites" | "favorite" => favorite,
                        "pinned" => pinned,
                        "tabs" => Section::Tabs(space),
                        _ => return None,
                    };
                } else if args["pinned"] == true {
                    to.section = pinned;
                } else if args["pinned"] == false {
                    to.section = Section::Tabs(space);
                }
                if let Some(before) = args["before"].as_str().map(key) {
                    to.at = self.list(&to).iter().position(|t| *t == before)?;
                } else if let Some(at) = args["index"].as_u64() {
                    to.at = at as usize;
                }
                if args["space"].is_string() && self.owner(to.section) != Some(space) {
                    return None;
                }
            }
        }
        if self.folders.contains_key(id)
            && (matches!(to.section, Section::Favorites(_))
                || (matches!(to.section, Section::Tabs(_)) && !self.unified()))
        {
            return None;
        }
        if to
            .parent
            .as_ref()
            .is_some_and(|parent| self.contains(id, parent))
        {
            return None;
        }
        Some(to)
    }

    pub(super) fn move_items(&mut self, cmd: &str, id: &str, args: &Value) -> bool {
        let Some(mut to) = self.destination(cmd, id, args) else {
            return false;
        };
        let group = if self.folders.contains_key(id) {
            vec![id.into()]
        } else {
            self.together(id)
        };
        if group.is_empty() {
            return false;
        }
        let unified = self.unified();
        for item in group {
            let Some(old) = self.locate(&item) else {
                continue;
            };
            let different_profile = self.owner(old.section).map(|i| self.profile_index(i))
                != self.owner(to.section).map(|i| self.profile_index(i));
            if old.section == to.section && old.parent == to.parent && old.at < to.at {
                to.at -= 1;
            }
            self.list_mut(&old).remove(old.at);
            if !matches!(to.section, Section::Tabs(_)) {
                self.give_home(&item);
            } else if (!unified || matches!(old.section, Section::Favorites(_)))
                && self.tabs.contains_key(&item)
            {
                self.tabs.get_mut(&item).unwrap().set_home(None);
            }
            if different_profile {
                for tab in self.flat(std::slice::from_ref(&item)) {
                    if let Some(tab) = self.tabs.get_mut(&tab) {
                        tab.page = Page::default();
                    }
                }
            }
            to.at = to.at.min(self.list(&to).len());
            self.insert(&to, item);
            to.at += 1;
        }
        self.marked.clear();
        self.settle(true);
        true
    }

    pub(super) fn new_folder(&mut self, args: &Value) -> bool {
        let parent = args["folder"]
            .as_str()
            .or_else(|| args["parent"].as_str())
            .map(key);
        let mut to = Place::root(if self.unified() {
            Section::Tabs(self.current)
        } else {
            Section::Pinned(self.current)
        });
        if let Some(parent) = parent {
            let Some(place) = self
                .locate(&parent)
                .filter(|_| self.folders.contains_key(&parent))
            else {
                return false;
            };
            to.section = place.section;
            to.parent = Some(parent);
        }
        let Some(space) = self.owner(to.section) else {
            return false;
        };
        let given = text(&args["name"]).unwrap_or_else(|| "New Folder".into());
        let name = unique_name(
            &given,
            self.folders
                .values()
                .filter(|f| self.locate(&f.id).and_then(|p| self.owner(p.section)) == Some(space))
                .map(|f| f.name.as_str()),
        );
        let moving = ids(&args["tabs"]);
        if let Some(first) = moving.first()
            && let Some(at) = self.list(&to).iter().position(|t| self.contains(t, first))
        {
            to.at = at + usize::from(self.folders.contains_key(&self.list(&to)[at]));
        }
        let folder = Folder {
            id: guid(),
            name,
            open: true,
            ..Folder::default()
        };
        let id = folder.id.clone();
        self.folders.insert(id.clone(), folder);
        self.insert(&to, id.clone());
        self.marked.clear();
        for tab in &moving {
            if self.tabs.contains_key(tab) {
                self.move_items("move", tab, &json!({"folder":id}));
            }
        }
        true
    }

    pub(super) fn edit_item(&mut self, cmd: &str, id: &str, args: &Value) -> bool {
        let title = text(&args["title"]).or_else(|| text(&args["name"]));
        if cmd == "rename" && self.tabs.contains_key(id) {
            if args.get("title").is_none() && args.get("name").is_none() {
                return false;
            }
            self.tabs.get_mut(id).unwrap().custom_title = title;
            return true;
        }
        let Some(p) = self.locate(id) else {
            return false;
        };
        let Some(folder) = self.folders.get_mut(id) else {
            return false;
        };
        match cmd {
            "rename" | "renameFolder" => {
                if let Some(name) = title {
                    folder.name = name;
                }
                for k in ["icon", "color"] {
                    if let Some(v) = args.get(k) {
                        folder.extra.insert(k.into(), v.clone());
                    }
                }
            }
            "toggleFolder" => folder.open = !folder.open,
            _ => {
                let space = self.owner(p.section).unwrap_or(self.current);
                let at = self.top_index(space, id);
                let folder = self.folders.remove(id).unwrap();
                self.list_mut(&p).remove(p.at);
                if cmd == "ungroup" {
                    self.list_mut(&p).splice(p.at..p.at, folder.items);
                } else {
                    for tab in self.flat(&folder.items).iter().rev() {
                        if let Some(t) = self.tabs.remove(tab) {
                            self.record(&t, space, at, false);
                        }
                    }
                    if self.spaces[space]
                        .selected
                        .as_ref()
                        .is_some_and(|s| !self.tabs.contains_key(s))
                    {
                        self.spaces[space].selected =
                            self.flat(&self.spaces[space].tabs).first().cloned();
                    }
                }
                self.settle(false);
            }
        }
        true
    }
}

pub(super) fn unique_name(given: &str, names: impl Iterator<Item = impl AsRef<str>>) -> String {
    let used: HashSet<_> = names.map(|s| s.as_ref().to_owned()).collect();
    let mut name = given.to_owned();
    let mut n = 2;
    while used.contains(&name) {
        name = format!("{given} {n}");
        n += 1;
    }
    name
}

impl Browser {
    fn rows(
        &self,
        section: Section,
        space: Option<usize>,
        tabs: &mut Vec<Value>,
        mut folders: Option<&mut Vec<Value>>,
    ) {
        let favorite = matches!(section, Section::Favorites(_));
        let pinned = matches!(section, Section::Pinned(_));
        let profile = match section {
            Section::Favorites(i) => &self.profiles[i].id,
            Section::Pinned(i) | Section::Tabs(i) => &self.spaces[i].profile,
        };
        let mut index = 0;
        self.walk(self.list(&Place::root(section)), None, &mut |id, parent| {
            if let Some(t) = self.tabs.get(id) {
                let (back, forward) = t.directions();
                tabs.push(json!({
                    "id":id, "url":t.url, "title":t.title,"customTitle":t.custom_title, "favicon":t.favicon,
                    "homeURL":t.home,"pinned":pinned,"favorite":favorite,"folder":parent,"muted":t.page.muted,
                    "space":space.map(|i| &self.spaces[i].id),"profile":profile,"marked":self.marked.contains(id),
                    "lastActive":t.last_active,"index":index,"awake":t.page.awake,"playing":t.page.playing,
                    "loading":t.page.loading,"canGoBack":back,"canGoForward":forward
                }));
            } else if let (Some(f), Some(rows)) = (self.folders.get(id), folders.as_mut()) {
                rows.push(json!({"id":id,"name":f.name,"open":f.open,"parent":parent,"color":f.extra.get("color"),
                    "icon":f.extra.get("icon"),"index":index,"pinned":pinned}));
            }
            index += 1;
        });
    }

    /// One entry per page, including a single copy of each profile's favourites.
    pub fn all_tabs(&self) -> Vec<Value> {
        let mut rows = Vec::with_capacity(self.tabs.len());
        for i in 0..self.profiles.len() {
            let section = Section::Favorites(i);
            self.rows(section, self.owner(section), &mut rows, None);
        }
        for i in 0..self.spaces.len() {
            self.rows(Section::Pinned(i), Some(i), &mut rows, None);
            self.rows(Section::Tabs(i), Some(i), &mut rows, None);
        }
        rows
    }

    pub fn ui(&self) -> Value {
        let mut tabs = vec![];
        let mut folders = vec![];
        for section in [
            Section::Favorites(self.profile_index(self.current)),
            Section::Pinned(self.current),
            Section::Tabs(self.current),
        ] {
            self.rows(section, Some(self.current), &mut tabs, Some(&mut folders));
        }
        let split = self.space().visible_split();
        let spaces: Vec<_> = self
            .spaces
            .iter()
            .map(|s| {
                json!({
                    "id":s.id,"name":s.name,"icon":s.icon,
                    "colorHex":s.color_hex,"profile":s.profile
                })
            })
            .collect();
        let profiles: Vec<_> = self
            .profiles
            .iter()
            .map(|p| json!({"id":p.id,"name":p.name,"icon":p.icon}))
            .collect();
        json!({
            "spaces":spaces,"currentSpace":self.current,"profiles":profiles,"sidebarVisible":self.sidebar_visible,
            "selected":self.space().selected,"tabs":tabs,"folders":folders,"private":self.private,
            "split":split.map(|s|s.tabs.as_slice()).unwrap_or_default(),
            "weights":split.map(|s|s.weights.as_slice()).unwrap_or_default(),
            "canReopen":!self.closed.is_empty()
        })
    }
}
