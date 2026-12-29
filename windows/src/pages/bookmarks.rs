use super::{Profile, Reply, array, display_host, icon_host, text, web_page};
use crate::core::Core;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::sync::Mutex;
use url::Url;

/// As stored by the core, including folders and separators, for the bar and menus.
pub fn bookmarks(core: &Core, profile: &str) -> Result<Vec<Value>, String> {
    match core.ask("bookmarks.list", json!({"profile":profile}))? {
        Value::Array(items) => Ok(items),
        _ => Err("Couldn’t read the bookmarks".into()),
    }
}

/// An existing bookmark keeps its folder, URL and position when renamed.
pub fn add_bookmark(core: &Core, profile: &str, url: &str, title: &str) -> Reply {
    if !web_page(url) {
        return Err("This page can’t be bookmarked".into());
    }
    let mut existing = core.ask("bookmarks.find", json!({"profile":profile, "url":url}))?;
    if let Some(id) = existing["id"].as_str() {
        core.ask(
            "bookmarks.update",
            json!({"profile":profile, "id":id, "title":title}),
        )?;
        existing["title"] = json!(title);
        Ok(existing)
    } else {
        core.ask(
            "bookmarks.add",
            json!({"profile":profile, "url":url, "title":title}),
        )
    }
}

/// Open All never runs bookmarklets, even in a folder inside another folder.
pub fn bookmark_urls(core: &Core, profile: &str, id: &str) -> Result<Vec<String>, String> {
    let items = bookmarks(core, profile)?;
    let mut urls = vec![];
    if let Some(found) = find(&items, id, None) {
        collect_urls(found.item, &mut urls);
    }
    Ok(urls)
}

fn collect_urls(item: &Value, out: &mut Vec<String>) {
    if let Some(children) = item["children"].as_array() {
        for child in children {
            collect_urls(child, out);
        }
    } else if let Some(url) = item["url"].as_str().filter(|url| web_page(url)) {
        out.push(url.into());
    }
}

struct Location<'a> {
    item: &'a Value,
    parent: Option<&'a str>,
    index: usize,
}

fn find<'a>(items: &'a [Value], id: &str, parent: Option<&'a str>) -> Option<Location<'a>> {
    for (index, item) in items.iter().enumerate() {
        let key = text(&item["id"]);
        if key.eq_ignore_ascii_case(id) {
            return Some(Location {
                item,
                parent,
                index,
            });
        }
        if let Some(found) = find(array(&item["children"]), id, Some(key)) {
            return Some(found);
        }
    }
    None
}

fn for_page(item: &Value) -> Value {
    let mut out = json!({"id":text(&item["id"]), "title":text(&item["title"])});
    if let Some(added) = item["added"].as_f64() {
        out["added"] = json!(added * 1000.0);
    }
    if item["separator"] == true {
        out["sep"] = json!(true);
    } else if let Some(children) = item["children"].as_array() {
        out["folder"] = json!(true);
        out["children"] = Value::Array(children.iter().map(for_page).collect());
    } else {
        let url = text(&item["url"]);
        out["url"] = json!(url);
        out["host"] = json!(display_host(url));
        out["iconHost"] = json!(icon_host(url));
        out["linkable"] = json!(
            Url::parse(url)
                .is_ok_and(|u| matches!(u.scheme(), "http" | "https" | "file" | "ftp" | "tuff"))
        );
    }
    out
}

/// The history of deletions is shared across the window's menus and pages, as on Windows.
struct Deleted {
    profile: String,
    item: Value,
    parent: Option<String>,
    index: usize,
}

static DELETED: Mutex<VecDeque<Deleted>> = Mutex::new(VecDeque::new());

fn destination(folder: &str, index: Option<u64>) -> Value {
    let mut to = json!({});
    if !folder.is_empty() {
        to["folder"] = json!(folder);
    }
    if let Some(index) = index {
        to["index"] = json!(index);
    }
    to
}

impl Profile<'_> {
    pub(super) fn bookmark_command(&self, cmd: &str, body: &Value) -> Reply {
        let id = text(&body["id"]);
        let mut to = destination(text(&body["folder"]), body["index"].as_u64());
        match cmd {
            "bm.tree" => {
                let list = self.call("bookmarks.list", json!({}))?;
                let items: Vec<_> = list
                    .as_array()
                    .ok_or("Couldn’t read the bookmarks")?
                    .iter()
                    .map(for_page)
                    .collect();
                let undo = DELETED
                    .lock()
                    .unwrap()
                    .back()
                    .is_some_and(|entry| entry.profile == self.id);
                Ok(json!({"items":items, "canUndo":undo}))
            }
            "bm.move" if !id.is_empty() => {
                to["id"] = json!(id);
                self.call("bookmarks.move", to)?;
                Ok(json!(true))
            }
            "bm.newFolder" => {
                to["name"] = json!(body["name"].as_str().unwrap_or("New Folder"));
                self.call("bookmarks.addFolder", to)?;
                Ok(json!(true))
            }
            "bm.edit" if !id.is_empty() && body["title"].is_string() => {
                let mut change = json!({"title":body["title"],"id":id});
                let url = text(&body["url"]).trim();
                if !url.is_empty() {
                    change["url"] = json!(url);
                }
                self.call("bookmarks.update", change)?;
                Ok(json!(true))
            }
            "bm.delete" if !id.is_empty() => {
                let list = self.call("bookmarks.list", json!({}))?;
                let Some(found) = find(array(&list), id, None) else {
                    return Ok(json!(false));
                };
                self.call("bookmarks.remove", json!({"id":id}))?;
                let mut stack = DELETED.lock().unwrap();
                stack.push_back(Deleted {
                    profile: self.id.into(),
                    item: found.item.clone(),
                    parent: found.parent.map(str::to_owned),
                    index: found.index,
                });
                if stack.len() > 20 {
                    stack.pop_front();
                }
                Ok(json!(true))
            }
            "bm.undo" => {
                let Some(entry) = DELETED
                    .lock()
                    .unwrap()
                    .pop_back_if(|entry| entry.profile == self.id)
                else {
                    return Ok(json!(false));
                };
                let result = self.undo(&entry);
                if result.is_err() {
                    DELETED.lock().unwrap().push_back(entry);
                }
                result
            }
            _ => Err("Unknown bookmark command".into()),
        }
    }

    fn undo(&self, entry: &Deleted) -> Reply {
        let mut folder = entry.parent.as_deref().unwrap_or_default();
        if !folder.is_empty() {
            let list = self.call("bookmarks.list", json!({}))?;
            if find(array(&list), folder, None).is_none() {
                folder = "";
            }
        }
        self.restore(&entry.item, folder, entry.index)
    }

    // The core assigns fresh IDs. Put each child in its recreated parent, in order.
    fn restore(&self, item: &Value, folder: &str, index: usize) -> Reply {
        let mut to = destination(folder, Some(index as u64));
        if item["separator"] == true {
            Ok(self.call("bookmarks.addSeparator", to)?["id"].clone())
        } else if let Some(children) = item["children"].as_array() {
            to["name"] = item["title"].clone();
            let added = self.call("bookmarks.addFolder", to)?;
            let id = added["id"].as_str().ok_or("Couldn’t restore folder")?;
            for (at, child) in children.iter().enumerate() {
                if let Err(error) = self.restore(child, id, at) {
                    // Older cores can read imported separators but can't create one.
                    // Keep the pages in the folder recoverable on those builds.
                    if child["separator"] == true && error.contains("bookmarks.addSeparator") {
                        continue;
                    }
                    // Avoid leaving half the folder behind if the user retries.
                    let _ = self.call("bookmarks.remove", json!({"id":id}));
                    return Err(error);
                }
            }
            Ok(json!(id))
        } else {
            to["title"] = item["title"].clone();
            to["url"] = item["url"].clone();
            Ok(self.call("bookmarks.add", to)?["id"].clone())
        }
    }
}
