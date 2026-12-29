//! Backups, startup restores, and the file side of browser imports. The Swift
//! core owns the stores and vaults. Only the WebView host can apply cookies.
use crate::core::Core;
use chrono::{DateTime, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::Mutex,
};
use uuid::Uuid;

mod archive;
mod create;
mod import;
mod profiles;
mod restore;
mod session;
mod sites;
#[cfg(test)]
mod tests;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
type Ask<'a> = dyn Fn(&str, Value) -> std::result::Result<Value, String> + 'a;
const INVALID: &str = "That file isn’t a Tuff backup.";
const NEWER: &str = "This backup was made by a newer Tuff. Update Tuff to open it.";
const INCOMPLETE: &str = "Part of this backup is missing or damaged. Nothing was restored.";
const ALL: &[&str] = &[
    "settings",
    "spaces",
    "tabs",
    "bookmarks",
    "history",
    "passwords",
    "cookies",
    "extensions",
    "sites",
    "downloads",
];
const WINDOWS_ONLY: &[&str] = &["extensions", "downloads"];
const AUTOMATIC: &[&str] = &["settings", "spaces", "tabs", "bookmarks"];

fn shared_files(item: &str) -> &'static [&'static str] {
    match item {
        "settings" => &["custom-bangs.json", "my-filters.txt"],
        "spaces" => &["link-routes.json"],
        "bookmarks" => &["bookmarks.json"],
        "history" => &["history.json"],
        "passwords" => &[
            "passwords.sealed",
            "passwords.key",
            "autofill.sealed",
            "autofill.key",
        ],
        "sites" => &["site-mods.json"],
        _ => &[],
    }
}

fn windows_files(item: &str) -> &'static [&'static str] {
    match item {
        "settings" => &["http-downloads.json", "reader.json"],
        "sites" => &["sites.json"],
        "downloads" => &["downloads.json", "torrents.json", "Torrents"],
        "extensions" => &["extensions.json"],
        _ => &[],
    }
}

// The built-in blocker and installer staging folders are managed by Tuff.
fn user_extension(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    name != "shield"
        && !name.ends_with(".old")
        && !["ublock-lite", "adding-", "removed-", ".tmp"]
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

fn extension_dirs(base: &Path) -> Result<BTreeSet<String>> {
    let mut dirs = BTreeSet::new();
    let root = base.join("Extensions");
    if root.try_exists()? {
        ensure_directory(&root)?;
        for entry in fs::read_dir(&root)? {
            let entry = entry?;
            let name = entry.file_name().into_string().map_err(|_| INVALID)?;
            if entry.file_type()?.is_dir() && user_extension(&name) {
                if !archive::safe_name(&name) {
                    return Err(INVALID.into());
                }
                dirs.insert(format!("Extensions/{name}"));
            }
        }
    }
    Ok(dirs)
}

fn ensure_directory(path: &Path) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_dir() || archive::is_reparse_point(&meta) {
        return Err(INVALID.into());
    }
    Ok(())
}

fn array(value: &Value) -> &[Value] {
    value.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn read(path: &Path) -> Result<Value> {
    let bytes = fs::read(path)?;
    Ok(serde_json::from_slice(
        bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes),
    )?)
}

fn optional(path: &Path) -> Result<Value> {
    if path.try_exists()? {
        read(path)
    } else {
        Ok(Value::Null)
    }
}

fn settings(data: &Path, p: &Value) -> Result<Value> {
    let settings = if p["settings"].is_object() {
        p["settings"].clone()
    } else {
        optional(&data.join("settings.json"))?
    };
    Ok(crate::settings::normalize(settings))
}

fn snapshot(data: &Path, p: &Value) -> Result<Value> {
    if p["session"].is_object() {
        Ok(p["session"].clone())
    } else {
        optional(&data.join("session.json"))
    }
}

fn save(path: &Path, value: &impl Serialize) -> Result<()> {
    let mut temp = tempfile::NamedTempFile::new_in(path.parent().ok_or(INVALID)?)?;
    serde_json::to_writer(&mut temp, value)?;
    temp.as_file().sync_all()?;
    temp.persist(path)?;
    Ok(())
}

fn selected(p: &Value, defaults: &[&str]) -> Result<Vec<&'static str>> {
    let items: Vec<_> = ALL
        .iter()
        .copied()
        .filter(|item| match p.get("items") {
            Some(given) => array(given).iter().any(|v| v == *item),
            None => defaults.contains(item),
        })
        .collect();
    if items.is_empty() {
        return Err("Choose something to include.".into());
    }
    if items.contains(&"tabs") && !items.contains(&"spaces") {
        return Err("Open tabs require Spaces.".into());
    }
    Ok(items)
}

fn file(p: &Value, method: &str) -> Option<PathBuf> {
    if let Some(path) = p["path"].as_str().filter(|s| !s.is_empty()) {
        return Some(path.into());
    }
    #[cfg(windows)]
    {
        let dialog = rfd::FileDialog::new();
        match method {
            "backup.create" => dialog
                .add_filter("Tuff backup", &["tuffbackup"])
                .set_file_name(format!(
                    "Tuff Backup {}.tuffbackup",
                    chrono::Local::now().format("%Y-%m-%d")
                ))
                .save_file(),
            "backup.open" => dialog
                .add_filter("Tuff backup", &["tuffbackup", "zip"])
                .pick_file(),
            "import.pick" => dialog
                .add_filter(
                    "Browser export",
                    &["zip", "csv", "html", "htm", "json", "txt"],
                )
                .pick_file(),
            _ => None,
        }
    }
    #[cfg(not(windows))]
    {
        let _ = method;
        None
    }
}

fn named(path: &Path) -> Value {
    json!({"path":path, "name":path.file_name().and_then(|v| v.to_str()).unwrap_or_default()})
}

/// Run before the core starts or any settings, session or store is read.
pub fn apply_pending(data: &Path) -> std::result::Result<(), String> {
    restore::apply(data).map_err(|e| e.to_string())
}

/// These commands are for the native host and trusted settings view. Never
/// forward backup.finish, backup.ack or an import's raw cookies to page script.
pub fn service(
    data: &Path,
    core: &Core,
    method: &str,
    params: &Value,
) -> std::result::Result<Value, String> {
    run(data, &|method, p| core.ask(method, p), method, params).map_err(|e| e.to_string())
}

fn run(data: &Path, ask: &Ask, method: &str, p: &Value) -> Result<Value> {
    if method.starts_with("import.") {
        return import::run(ask, method, p);
    }
    let path = if matches!(method, "backup.create" | "backup.open" | "backup.restore") {
        let Some(path) = file(p, method) else {
            return Ok(Value::Null);
        };
        path
    } else {
        PathBuf::new()
    };
    // A timer and a settings window can both start work on the same files.
    static WORK: Mutex<()> = Mutex::new(());
    let _work = WORK.lock().unwrap_or_else(|e| e.into_inner());
    match method {
        "backup.create" => {
            let defaults: Vec<_> = ALL
                .iter()
                .copied()
                .filter(|i| !matches!(*i, "passwords" | "cookies"))
                .collect();
            let items = selected(p, &defaults)?;
            create::backup(data, ask, p, &path, &items, p["password"].as_str())?;
            Ok(named(&path))
        }
        "backup.open" | "backup.restore" => {
            restore::open(data, ask, p, &path, method == "backup.restore")
        }
        "backup.status" | "backup.schedule" | "backup.tick" => {
            create::schedule(data, ask, method, p)
        }
        "backup.finish" | "backup.ack" => restore::finish(data, ask, method, p),
        _ => Err("Unknown backup request.".into()),
    }
}

#[cfg(windows)]
pub use profiles::web::{read_cookies, write_cookies};
