use super::*;

const HISTORY_LIMIT: usize = 50;
const CLOSED_LIMIT: usize = 50;
const ARCHIVE_LIMIT: usize = 2000;
const ARCHIVE_AGE: f64 = 30.0 * 86400.0;

/// The part of the saved list owned by this WebView. Entry IDs are valid only
/// for that view, so they must never be serialized with the tab.
#[derive(Clone)]
pub(super) struct LiveHistory {
    ids: Vec<i64>,
    index: usize,
}

impl Tab {
    pub(super) fn clear_history(&mut self) {
        self.page.history = None;
        self.page.navigating = false;
        self.back_forward = None;
        self.extra.remove("history");
        self.extra.remove("historyStored");
        self.extra.remove("sessionState");
        self.extra.remove("homeLanding");
    }

    pub(super) fn directions(&self) -> (bool, bool) {
        let Some(history) = &self.back_forward else {
            return (false, false);
        };
        let at = history["index"].as_u64().unwrap_or_default() as usize;
        (at > 0, at + 1 < array(&history["pages"]).len())
    }

    // Keep the current page's URL in the tab only. A data URL can be megabytes.
    pub(super) fn check_history(&mut self) {
        let Some(mut h) = self.back_forward.take() else {
            return;
        };
        let Some(mut index) = h["index"].as_u64().map(|n| n as usize) else {
            return;
        };
        let Some(pages) = h.get_mut("pages").and_then(Value::as_array_mut) else {
            return;
        };
        if index >= pages.len() || pages.iter().any(|p| !p["url"].is_string()) {
            return;
        }
        pages[index]["url"] = json!("");
        let mut at = 0;
        let current = index;
        pages.retain(|p| {
            let keep = at == current
                || p["url"]
                    .as_str()
                    .unwrap_or_default()
                    .encode_utf16()
                    .take(4097)
                    .count()
                    <= 4096;
            if !keep && at < current {
                index -= 1;
            }
            at += 1;
            keep
        });
        if pages.len() < 2 {
            return;
        }
        if pages.len() > HISTORY_LIMIT {
            let drop = (pages.len() - HISTORY_LIMIT).min(index);
            pages.drain(..drop);
            index -= drop;
            pages.truncate(HISTORY_LIMIT);
        }
        h["index"] = json!(index);
        self.back_forward = Some(h);
    }

    fn navigate(&mut self, url: String) {
        if self.address() == url {
            return;
        }
        self.page.history = None;
        self.page.navigating = true;
        if !blank(self.address()) {
            let mut history = self
                .back_forward
                .take()
                .unwrap_or_else(|| json!({"pages":[],"index":0}));
            let at = history["index"].as_u64().unwrap_or_default() as usize;
            let pages = history["pages"].as_array_mut().unwrap();
            pages.resize(at + 1, json!({}));
            pages[at]["url"] = json!(self.address());
            pages[at]["title"] = json!(self.title);
            pages.push(json!({"url":"","title":""}));
            history["index"] = json!(at + 1);
            self.back_forward = Some(history);
            self.check_history();
        }
        self.url = Some(url);
        self.title.clear();
        self.favicon = None;
    }

    fn go_to(&mut self, cmd: &str, args: &Value) -> bool {
        let Some(h) = &mut self.back_forward else {
            return false;
        };
        let at = h["index"].as_u64().unwrap_or_default() as usize;
        let to = match cmd {
            "back" => at.checked_sub(1),
            "forward" => Some(at + 1),
            _ => args["index"].as_u64().map(|n| n as usize),
        };
        let pages = h["pages"].as_array_mut().unwrap();
        let Some(to) = to.filter(|i| *i != at && *i < pages.len()) else {
            return false;
        };
        pages[at]["url"] = json!(self.url.as_deref().unwrap_or_default());
        pages[at]["title"] = json!(self.title);
        self.url = text(&pages[to]["url"]);
        self.title = text(&pages[to]["title"]).unwrap_or_default();
        self.favicon = None;
        pages[to]["url"] = json!("");
        h["index"] = json!(to);
        self.page = Page {
            muted: self.page.muted,
            opener: self.page.opener.take(),
            ..Page::default()
        };
        true
    }

    // Page.getNavigationHistory returns only this view's pages. Keep the
    // restored pages on either side, including Forward after a redirect.
    fn update_history(&mut self, live: &Value) -> Option<()> {
        let at = live["currentIndex"].as_u64()? as usize;
        let entries = live["entries"].as_array()?;
        let current = entries.get(at)?;
        let url = current["url"].as_str()?;
        if self.page.history.is_none() && entries.len() == 1 && blank(url) {
            return None;
        }
        let mut ids = Vec::new();
        let mut pages = Vec::new();
        let mut index = 0;
        for (i, entry) in entries.iter().enumerate() {
            let address = entry["url"].as_str()?;
            if i == at {
                index = pages.len();
            } else if blank(address) || address.encode_utf16().take(4097).count() > 4096 {
                continue;
            }
            ids.push(entry["id"].as_i64()?);
            pages.push(json!({"url":address,"title":entry["title"].as_str().unwrap_or_default()}));
        }

        let mut history = self
            .back_forward
            .take()
            .unwrap_or_else(|| json!({"index":0,"pages":[]}));
        let old = history["index"].as_u64().unwrap_or_default() as usize;
        let old_pages = array(&history["pages"]);
        let (start, end, new_page) = if self.page.navigating {
            // An explicit navigation already appended a placeholder. A view
            // kept alive reports the pages leading to it again.
            (old.saturating_sub(index), old + 1, true)
        } else if let Some(previous) = &self.page.history {
            let replaced = ids.len() == previous.ids.len()
                && index + 1 == ids.len()
                && index == previous.index
                && entries.len() < HISTORY_LIMIT;
            (
                old.saturating_sub(previous.index),
                old + (previous.ids.len() - previous.index),
                !replaced && !previous.ids.contains(ids.last().unwrap()),
            )
        } else {
            (old, old + 1, pages.len() > 1)
        };
        let mut merged = old_pages[..start].to_vec();
        merged.extend(pages);
        if !new_page {
            merged.extend_from_slice(old_pages.get(end..).unwrap_or_default());
        }
        history["index"] = json!(start + index);
        history["pages"] = Value::Array(merged);
        self.url = Some(url.to_owned());
        self.title = text(&current["title"]).unwrap_or_default();
        self.back_forward = Some(history);
        self.check_history();
        self.page.navigating = false;
        self.page.history = Some(LiveHistory { ids, index });
        Some(())
    }

    pub(super) fn change(&mut self, cmd: &str, args: &Value) -> bool {
        match cmd {
            "navigate" => {
                let Some(url) = text(&args["url"]) else {
                    return false;
                };
                self.navigate(url);
            }
            "update" => {
                // Host notifications, including redirects, replace the current entry.
                if let Some(live) = args.get("liveHistory") {
                    self.update_history(live);
                }
                if let Some(url) = text(&args["url"]) {
                    self.url = Some(url);
                }
                if let Some(title) = args["title"].as_str() {
                    self.title = title.into();
                }
                if args.get("favicon").is_some() {
                    self.favicon = text(&args["favicon"]);
                }
                if let Some(history) = args.get("backForward") {
                    self.page.history = None;
                    self.page.navigating = false;
                    self.back_forward = Some(history.clone());
                    self.check_history();
                }
                for (k, v) in [
                    ("awake", &mut self.page.awake),
                    ("loading", &mut self.page.loading),
                    ("playing", &mut self.page.playing),
                    ("muted", &mut self.page.muted),
                    ("floating", &mut self.page.floating),
                    ("usesCamera", &mut self.page.camera),
                    ("usesMicrophone", &mut self.page.microphone),
                    ("unsaved", &mut self.page.unsaved),
                ] {
                    if let Some(value) = args[k].as_bool() {
                        *v = value;
                    }
                }
            }
            "mute" => self.page.muted = args["muted"].as_bool().unwrap_or(!self.page.muted),
            "setHome" => self.set_home(self.url.clone()),
            "goHome" => self.return_home(),
            "sleep" => {
                self.page.awake = false;
                self.page.history = None;
                self.page.navigating = false;
            }
            _ => return self.go_to(cmd, args),
        }
        true
    }
}

impl Browser {
    /// Chromium can omit script-initiated navigations from its Back button
    /// even while the document's history still has an adjacent entry.
    pub fn adjacent_entry(&self, id: &str, back: bool) -> Option<i64> {
        let history = self.tabs.get(id)?.page.history.as_ref()?;
        let index = if back {
            history.index.checked_sub(1)?
        } else {
            history.index + 1
        };
        history.ids.get(index).copied()
    }

    pub(super) fn record(&mut self, tab: &Tab, space: usize, index: usize, archive: bool) {
        if blank(tab.address()) {
            return;
        }
        let time = now();
        let mut saved = json!({"id":guid(),"url":tab.url,"title":tab.title,"spaceID":self.spaces[space].id,"profileID":self.spaces[space].profile});
        if let Some(h) = &tab.back_forward {
            saved["backForward"] = h.clone();
        }
        let (entries, limit) = if archive {
            self.expire_archive();
            saved["archivedAt"] = json!(time);
            if let Some(title) = &tab.custom_title {
                saved["title"] = json!(title);
            } else if tab.title.trim().is_empty() {
                let url = Url::parse(tab.address()).ok();
                let host = url
                    .as_ref()
                    .and_then(Url::host_str)
                    .unwrap_or(tab.address());
                saved["title"] = json!(host.strip_prefix("www.").unwrap_or(host));
            }
            (&mut self.archived, ARCHIVE_LIMIT)
        } else {
            if let Some(custom) = &tab.custom_title {
                saved["customTitle"] = json!(custom);
            }
            saved["index"] = json!(index);
            saved["closedAt"] = json!(time);
            (&mut self.closed, CLOSED_LIMIT)
        };
        entries.push(saved);
        entries.drain(..entries.len().saturating_sub(limit));
    }

    pub(super) fn reopen(&mut self, id: Option<&str>, archive: bool) -> bool {
        let from = if archive {
            &mut self.archived
        } else {
            &mut self.closed
        };
        let Some((at, owner)) = from
            .iter()
            .enumerate()
            .rev()
            .filter(|(_, t)| id.is_none_or(|id| t["id"] == id))
            .find_map(|(at, t)| {
                self.profiles
                    .iter()
                    .position(|p| t["profileID"] == p.id)
                    .map(|p| (at, p))
            })
        else {
            return false;
        };
        let saved = from.remove(at);
        let profile = &self.profiles[owner].id;
        let space = self
            .spaces
            .iter()
            .position(|s| saved["spaceID"] == s.id && &s.profile == profile)
            .or_else(|| (&self.space().profile == profile).then_some(self.current))
            .or_else(|| self.spaces.iter().position(|s| &s.profile == profile))
            .unwrap_or_else(|| {
                let p = &self.profiles[owner];
                let space = self.fresh_space(p.name.clone(), p.id.clone());
                self.spaces.push(space);
                self.spaces.len() - 1
            });
        let mut tab = Tab::new(text(&saved["url"]));
        tab.title = text(&saved["title"]).unwrap_or_default();
        tab.custom_title = text(&saved["customTitle"]);
        tab.back_forward = saved.get("backForward").cloned();
        tab.check_history();
        let id = tab.id.clone();
        self.tabs.insert(id.clone(), tab);
        let mut p = Place::root(Section::Tabs(space));
        p.at = if archive {
            0
        } else {
            saved["index"].as_u64().unwrap_or_default() as usize
        };
        self.insert(&p, id.clone());
        self.select(&id)
    }

    pub fn expire_archive(&mut self) -> bool {
        let before = self.archived.len();
        let oldest = now() - ARCHIVE_AGE;
        self.archived
            .retain(|t| t["archivedAt"].as_f64().is_some_and(|v| v >= oldest));
        self.archived
            .drain(..self.archived.len().saturating_sub(ARCHIVE_LIMIT));
        before != self.archived.len()
    }

    pub fn tabs_to_unload(&self) -> List {
        let minutes = self.settings["general"]["sleepAfterMinutes"]
            .as_f64()
            .unwrap_or(30.0);
        if minutes <= 0.0 {
            return vec![];
        }
        let cutoff = now() - minutes * 60.0;
        let visible = self.visible();
        self.tabs
            .values()
            .filter(|t| {
                t.page.awake && !t.page.busy() && t.last_active < cutoff && !visible.contains(&t.id)
            })
            .map(|t| t.id.clone())
            .collect()
    }

    pub fn tabs_to_archive(&self) -> List {
        let hours = self.settings["tabs"]["closeIdleAfterHours"]
            .as_f64()
            .unwrap_or_default();
        if hours <= 0.0 || self.private {
            return vec![];
        }
        let cutoff = now() - hours * 3600.0;
        let mut except: HashSet<_> = self.visible().into_iter().collect();
        for split in self.spaces.iter().filter_map(|s| s.split.as_ref()) {
            except.extend(split.tabs.iter().cloned());
        }
        self.spaces
            .iter()
            .flat_map(|s| self.flat(&s.tabs))
            .filter(|id| {
                let t = &self.tabs[id];
                t.home.is_none() && !except.contains(id) && !t.page.busy() && t.last_active < cutoff
            })
            .collect()
    }

    pub(super) fn forget(&mut self, profile: &str, spaces_to: Option<&str>) {
        let owned: HashSet<_> = self
            .spaces
            .iter()
            .filter(|s| s.profile == profile)
            .map(|s| s.id.clone())
            .collect();
        for list in [&mut self.closed, &mut self.archived] {
            list.retain(|t| {
                if let Some(p) = t["profileID"].as_str() {
                    p != profile
                } else {
                    !t["spaceID"].as_str().is_some_and(|id| owned.contains(id))
                }
            });
        }
        for name in ["windows", "closedWindows"] {
            let Some(windows) = self.window.get_mut(name).and_then(Value::as_array_mut) else {
                continue;
            };
            windows.retain_mut(|saved| {
                let mut other = Self::restore(saved.take());
                other.forget(profile, spaces_to);
                let current = other.space().id.clone();
                if let Some(to) = spaces_to {
                    for s in &mut other.spaces {
                        if s.profile == profile {
                            s.profile = to.into();
                        }
                    }
                    if !other.profiles.iter().any(|p| p.id == to)
                        && let Some(fallback) = self.profiles.iter().find(|p| p.id == to)
                    {
                        other.profiles.push(Profile {
                            favorites: vec![],
                            ..fallback.clone()
                        });
                    }
                } else if name == "closedWindows" {
                    other.spaces.retain(|s| s.profile != profile);
                }
                if name == "closedWindows" || spaces_to.is_some() {
                    other.profiles.retain(|p| p.id != profile);
                }
                if other.spaces.is_empty() || other.profiles.is_empty() {
                    return false;
                }
                other.current = other.space_index(&current).unwrap_or(0);
                other.settle(false);
                if name == "closedWindows" && !other.tabs.values().any(|t| !blank(t.address())) {
                    return false;
                }
                *saved = other.snapshot(true, true);
                true
            });
        }
    }
}
