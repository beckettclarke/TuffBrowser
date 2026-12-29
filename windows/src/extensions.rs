//! Extension management for trusted Tuff UI. Installation has two distinct
//! steps: inspect a private staged copy, then commit that copy on confirmation.
use crate::core::Core;
use manifest::Entry;
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use tempfile::{NamedTempFile, TempDir};
use uuid::Uuid;

mod blocker;
mod firefox;
mod manifest;
mod package;
#[cfg(windows)]
mod profiles;
#[cfg(test)]
mod tests;
mod updates;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
const SHIELD: &str = "klionaaimldpejdpfcfjpnpgaphhllom";
const FILTER_LIMIT: usize = 4 << 20;

fn write(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut file = NamedTempFile::new_in(path.parent().ok_or("Missing extension folder.")?)?;
    file.write_all(bytes)?;
    file.persist(path)?;
    Ok(())
}

fn save(path: &Path, value: &Value) -> Result<()> {
    write(path, &serde_json::to_vec(value)?)
}

// Stage and destination are siblings so no copy can leave a partial install.
// Restore the old folder if the rename or the metadata save fails.
fn replace_folder(
    staged: &Path,
    destination: &Path,
    commit: impl FnOnce() -> Result<()>,
) -> Result<()> {
    let previous = destination.with_extension(format!("{}.old", Uuid::new_v4()));
    let had_old = destination.try_exists()?;
    if had_old {
        fs::rename(destination, &previous)?;
    }
    if let Err(e) = fs::rename(staged, destination) {
        if had_old {
            fs::rename(previous, destination)?;
        }
        return Err(e.into());
    }
    if let Err(e) = commit() {
        fs::rename(destination, staged)?;
        if had_old {
            fs::rename(previous, destination)?;
        }
        return Err(e);
    }
    if had_old {
        thread::spawn(move || {
            let _ = fs::remove_dir_all(previous);
        });
    }
    Ok(())
}

enum Source {
    Store(String, String),
    Firefox(firefox::Addon),
    Local(PathBuf, Option<String>),
    Pick(bool),
}

impl Source {
    fn from_link(url: &str, catalog: &Catalog) -> Result<Self> {
        let (source, id) = package::store(url).ok_or(
            "Use a Chrome Web Store, Edge Add-ons or Firefox Add-ons link, or a Chrome extension ID.",
        )?;
        if source == "firefox" {
            if let Some(entry) = catalog
                .entries
                .iter()
                .find(|e| e.record["source"] == "firefox" && e.record["storeId"] == id)
            {
                return Self::for_entry(entry);
            }
            return Ok(Self::Firefox(firefox::Addon::new(id)));
        }
        Ok(Self::Store(source.into(), id))
    }

    fn for_entry(entry: &Entry) -> Result<Self> {
        let source = entry.record["source"].as_str().unwrap_or_default();
        match source {
            "unpacked" => Ok(Self::Local(
                entry.record["path"]
                    .as_str()
                    .ok_or("Choose the extension folder again.")?
                    .into(),
                Some(
                    entry.manifest["key"]
                        .as_str()
                        .ok_or("Choose the extension again.")?
                        .to_owned(),
                ),
            )),
            "chrome" | "edge" => Ok(Self::Store(source.to_owned(), entry.id().into())),
            "firefox" => Ok(Self::Firefox(firefox::Addon::installed(entry)?)),
            _ => Err("Choose an extension from a supported store.".into()),
        }
    }

    fn prepare(self, root: &Path, major: u32) -> Result<Option<Review>> {
        self.stage(root, major, None)
    }

    fn stage(self, root: &Path, major: u32, installed: Option<&str>) -> Result<Option<Review>> {
        let stage = tempfile::Builder::new()
            .prefix("adding-")
            .tempdir_in(root)?;
        let entry = match self {
            Self::Store(source, id) => {
                if let Some(version) = installed
                    && !package::available(&source, &id, major, version)?
                {
                    return Ok(None);
                }
                let key = package::from_store(&source, &id, major, stage.path())?;
                Entry::prepare(stage.path(), key, &source, None)?
            }
            Self::Firefox(addon) => {
                let Some(entry) = addon.fetch(stage.path(), installed)? else {
                    return Ok(None);
                };
                entry
            }
            Self::Local(path, key) => {
                package::local(&path, stage.path())?;
                let key = match key {
                    Some(key) => key,
                    None => package::new_key()?,
                };
                Entry::prepare(stage.path(), key, "unpacked", Some(&path))?
            }
            Self::Pick(folder) => {
                let Some(path) = pick(folder)? else {
                    return Ok(None);
                };
                return Self::Local(path, None).prepare(root, major);
            }
        };
        Ok(Some(Review {
            entry,
            stage,
            token: Uuid::new_v4().to_string(),
            created: Instant::now(),
        }))
    }
}

#[cfg(windows)]
fn pick(folder: bool) -> Result<Option<PathBuf>> {
    let dialog = rfd::FileDialog::new().set_title("Choose an extension");
    Ok(if folder {
        dialog.pick_folder()
    } else {
        dialog
            .add_filter("Browser extensions", &["crx", "xpi", "zip"])
            .pick_file()
    })
}

#[cfg(not(windows))]
fn pick(_: bool) -> Result<Option<PathBuf>> {
    Err("File selection requires Windows.".into())
}

struct Review {
    entry: Entry,
    stage: TempDir,
    token: String,
    created: Instant,
}

impl Review {
    fn details(&self) -> Value {
        let record = &self.entry.record;
        json!({"token":self.token, "name":record["name"], "version":record["version"],
            "source":record["source"], "permissions":self.entry.review()})
    }

    fn expired(&self) -> bool {
        self.created.elapsed() > Duration::from_secs(600)
    }
}

struct Catalog {
    data: PathBuf,
    root: PathBuf,
    entries: Vec<Entry>,
    // Never overwrite an unreadable registry with an empty list.
    read_error: Option<String>,
}

impl Catalog {
    fn load(data: &Path) -> Self {
        let root = data.join("Extensions");
        let mut entries = Vec::new();
        let loaded = (|| -> Result<()> {
            fs::create_dir_all(&root)?;
            let list = data.join("extensions.json");
            if !list.try_exists()? {
                return Ok(());
            }
            let records: Vec<Value> = serde_json::from_slice(&fs::read(list)?)?;
            let mut ids = HashSet::new();
            for record in records {
                let Some(id) = record["id"].as_str() else {
                    continue;
                };
                if !package::valid_id(id) || id == SHIELD || !ids.insert(id.to_owned()) {
                    continue;
                }
                let folder = root.join(id);
                let mut entry = Entry::read(&folder, record);
                if let Err(e) = entry.write(&folder) {
                    entry.error = Some(e.to_string());
                }
                entries.push(entry);
            }
            Ok(())
        })();
        Self {
            data: data.into(),
            root,
            entries,
            read_error: loaded.err().map(|e| e.to_string()),
        }
    }

    fn find(&self, id: &str) -> Result<&Entry> {
        self.entries
            .iter()
            .find(|e| e.id() == id)
            .ok_or_else(|| "This extension isn’t installed.".into())
    }

    fn persist(&self, id: &str, new: Option<&Entry>) -> Result<()> {
        if let Some(error) = &self.read_error {
            return Err(error.clone().into());
        }
        let mut records = self
            .entries
            .iter()
            .filter_map(|e| {
                if e.id() == id {
                    new.map(|n| &n.record)
                } else {
                    Some(&e.record)
                }
            })
            .collect::<Vec<_>>();
        if let Some(entry) = new
            && self.find(id).is_err()
        {
            records.push(&entry.record);
        }
        save(&self.data.join("extensions.json"), &json!(records))
    }

    fn install(&mut self, review: Review) -> Result<String> {
        let Review {
            mut entry, stage, ..
        } = review;
        let id = entry.id().to_owned();
        let folder = self.root.join(&id);
        if let Ok(old) = self.find(&id) {
            if old.record["source"] != entry.record["source"]
                || (entry.record["source"] == "firefox"
                    && (old.record["storeId"] != entry.record["storeId"]
                        || (!old.record["storeGuid"].is_null()
                            && old.record["storeGuid"] != entry.record["storeGuid"])))
            {
                return Err("An extension from a different source already uses this ID.".into());
            }
            // An update cannot remove user-imposed limits or carry forward
            // grants for optional permissions from a different manifest.
            let mut record = old.record.clone();
            for field in ["name", "description", "version", "versionName", "path"] {
                record[field] = entry.record[field].clone();
            }
            if entry.record["source"] == "firefox" {
                record["storeGuid"] = entry.record["storeGuid"].clone();
            }
            record["morePermissions"] = json!([]);
            record["moreSites"] = json!([]);
            entry.record = record;
        } else if folder.try_exists()? {
            return Err("This extension’s folder is already in use.".into());
        }
        entry.record["granted"] = json!(entry.review());
        entry.write(stage.path())?;
        replace_folder(stage.path(), &folder, || self.persist(&id, Some(&entry)))?;
        self.entries.retain(|e| e.id() != id);
        self.entries.push(entry);
        Ok(id)
    }

    fn set(&mut self, id: &str, key: &str, value: &Value) -> Result<bool> {
        let old = self.find(id)?;
        let mut next = old.clone();
        next.set(key, value)?;
        let reload = next.limited() != old.limited();
        let folder = self.root.join(id);
        if reload {
            next.write(&folder)?;
        }
        if let Err(e) = self.persist(id, Some(&next)) {
            if reload {
                old.write(&folder)?;
            }
            return Err(e);
        }
        self.entries
            .iter_mut()
            .find(|e| e.id() == id)
            .unwrap()
            .record = next.record;
        Ok(reload)
    }

    fn remove(&mut self, id: &str) -> Result<()> {
        self.find(id)?;
        self.persist(id, None)?;
        self.entries.retain(|e| e.id() != id);
        let path = self.root.join(id);
        // Move the directory away from the stable path before a reinstall.
        if path.exists() {
            let old = self.root.join(format!("removed-{}", Uuid::new_v4()));
            if let Err(e) = fs::rename(&path, &old) {
                return Err(
                    format!("Removed the extension, but couldn’t delete its files: {e}").into(),
                );
            }
            thread::spawn(move || {
                let _ = fs::remove_dir_all(old);
            });
        }
        Ok(())
    }
}

pub struct Extensions {
    core: Core,
    catalog: Catalog,
    blocker: blocker::Blocker,
    filters: String,
    major: u32,
    updates: updates::Updates,
    preparing: Option<JoinHandle<std::result::Result<Option<Review>, String>>>,
    review: Option<Review>,
    error: Option<String>,
    #[cfg(windows)]
    profiles: profiles::Profiles,
}

impl Extensions {
    pub fn new(data: &Path, core: Core) -> Self {
        let catalog = Catalog::load(data);
        let blocker = blocker::Blocker::new(&catalog.root);
        let filters = fs::read_to_string(data.join("my-filters.txt")).unwrap_or_default();
        Self {
            core,
            catalog,
            blocker,
            filters,
            major: 140,
            updates: updates::Updates::new(),
            preparing: None,
            review: None,
            error: None,
            #[cfg(windows)]
            profiles: profiles::Profiles::default(),
        }
    }

    pub fn configure(&mut self, settings: &Value) {
        self.updates.configure(settings);
        if self.blocker.configure(settings, &self.filters) {
            self.changed(None, false);
        }
    }

    #[cfg(windows)]
    pub fn attach(
        &mut self,
        web: &webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2,
        profile: &str,
        settings: &Value,
        private: bool,
    ) -> windows::core::Result<()> {
        self.configure(settings);
        self.major = self.profiles.attach(web, profile, private)?;
        self.tick();
        Ok(())
    }

    #[cfg(windows)]
    pub fn ready(&self, profile: &str, private: bool) -> bool {
        self.profiles.ready(profile, private)
    }

    #[cfg(windows)]
    pub fn forget_app(&mut self, profile: &str) {
        self.profiles.forget_app(profile);
    }

    pub fn forget_private(&mut self) {
        #[cfg(windows)]
        self.profiles.forget_private();
    }

    pub fn list(&self) -> Value {
        Value::Array(
            self.catalog
                .entries
                .iter()
                .map(|entry| {
                    let item = entry.summary();
                    #[cfg(windows)]
                    if let Some(error) = self.profiles.error(entry.id()) {
                        let mut item = item;
                        item["error"] = json!(error);
                        return item;
                    }
                    item
                })
                .collect(),
        )
    }

    /// Use this list for toolbar buttons. Settings displays every entry.
    pub fn running(&self, profile: &str, private: bool) -> Value {
        Value::Array(
            self.catalog
                .entries
                .iter()
                .filter(|e| e.runs(profile, private))
                .map(Entry::summary)
                .collect(),
        )
    }

    fn changed(&mut self, id: Option<&str>, reload: bool) {
        #[cfg(windows)]
        self.profiles.changed(id, reload);
        #[cfg(not(windows))]
        let _ = (id, reload);
    }

    pub fn tick(&mut self) {
        if self.preparing.as_ref().is_some_and(JoinHandle::is_finished) {
            match self
                .preparing
                .take()
                .unwrap()
                .join()
                .unwrap_or_else(|_| Err("Installation stopped.".into()))
            {
                Ok(review) => self.review = review,
                Err(error) => self.error = Some(error),
            }
        }
        if self.review.as_ref().is_some_and(Review::expired) {
            self.review = None;
            self.error =
                Some("The installation request expired. Choose the extension again.".into());
        }
        if self.preparing.is_none()
            && self.review.is_none()
            && let Some(update) = self.updates.next(&self.catalog, self.major)
        {
            match self.catalog.install(update) {
                Ok(id) => self.changed(Some(&id), true),
                Err(error) => eprintln!("Couldn’t update an extension: {error}"),
            }
        }
        if self.blocker.tick(&self.catalog.root) {
            self.changed(None, true);
        }
        #[cfg(windows)]
        self.profiles.tick(&self.catalog, &self.blocker);
    }

    pub fn action(&mut self, cmd: &str, args: &Value) -> std::result::Result<Value, String> {
        self.command(cmd, args).map_err(|e| e.to_string())
    }

    fn command(&mut self, cmd: &str, args: &Value) -> Result<Value> {
        let id = args["id"].as_str().unwrap_or_default();
        match cmd {
            "filters.get" => return Ok(json!(self.filters)),
            "filters.problems" | "filters.save" => {
                let text = args["text"].as_str().ok_or("Enter the filter rules.")?;
                if text.len() > FILTER_LIMIT {
                    return Err("Filter rules must fit in 4 MB.".into());
                }
                if cmd == "filters.problems" {
                    return Ok(self.core.ask("filters.problems", json!({"text":text}))?);
                }
                write(&self.catalog.data.join("my-filters.txt"), text.as_bytes())?;
                self.filters = text.to_owned();
                self.blocker.set_filters(text);
                self.changed(None, false);
            }
            "extensions.list" => return Ok(self.list()),
            "extensions.status" => {
                self.tick();
                let status = self.error.take();
                #[cfg(windows)]
                let blocker_error = self
                    .profiles
                    .error(blocker::FOLDER)
                    .or_else(|| self.profiles.error(SHIELD));
                #[cfg(not(windows))]
                let blocker_error: Option<&str> = None;
                return Ok(json!({"busy":self.preparing.is_some(),
                    "error":status.as_ref().or(self.catalog.read_error.as_ref()),
                    "review":self.review.as_ref().map(Review::details),
                    "blockerVersion":self.blocker.version,
                    "blockerError":blocker_error.or(self.blocker.error.as_deref()),
                    "shield":self.blocker.shield}));
            }
            "extensions.add" | "extensions.reload" | "extensions.update" => {
                if self.preparing.is_some() || self.review.is_some() {
                    return Err("Finish reviewing the current extension first.".into());
                }
                let source = if cmd != "extensions.add" {
                    Source::for_entry(self.catalog.find(id)?)?
                } else if let Some(url) = args["url"].as_str() {
                    Source::from_link(url, &self.catalog)?
                } else {
                    match args["pick"].as_str() {
                        Some("folder") => Source::Pick(true),
                        Some("file") => Source::Pick(false),
                        _ => return Err("Choose an extension from a store, file or folder.".into()),
                    }
                };
                let installed = if cmd == "extensions.update" {
                    let entry = self.catalog.find(id)?;
                    if entry.record["source"] == "firefox" && entry.error.is_some() {
                        // A legacy conversion needs a fresh review even at the same version.
                        None
                    } else {
                        entry.record["version"].as_str().map(str::to_owned)
                    }
                } else {
                    None
                };
                let root = self.catalog.root.clone();
                let major = self.major;
                self.error = None;
                self.preparing = Some(thread::spawn(move || {
                    let review = source.prepare(&root, major).map_err(|e| e.to_string())?;
                    if let (Some(review), Some(version)) = (&review, installed)
                        && !package::newer(
                            review.entry.record["version"].as_str().unwrap_or_default(),
                            &version,
                        )
                    {
                        return Err("This extension is up to date.".into());
                    }
                    Ok(review)
                }));
                return Ok(json!({"busy":true}));
            }
            "extensions.confirm" => {
                let current = self
                    .review
                    .as_ref()
                    .ok_or("No extension is awaiting confirmation.")?;
                if args["token"].as_str() != Some(&current.token) || current.expired() {
                    return Err("This installation request is no longer valid.".into());
                }
                let allow = args["allow"]
                    .as_bool()
                    .ok_or("Confirm or cancel the installation.")?;
                let review = self.review.take().unwrap();
                if allow {
                    let id = self.catalog.install(review)?;
                    self.changed(Some(&id), true);
                    return Ok(json!({"id":id}));
                }
            }
            "extensions.set" => {
                let key = args["key"].as_str().ok_or("Missing extension setting.")?;
                let reload = self.catalog.set(id, key, &args["value"])?;
                if key != "pinned" {
                    self.changed(
                        Some(id),
                        reload || matches!(key, "enabled" | "allowIncognito" | "linkedTo"),
                    );
                }
            }
            "extensions.remove" => {
                self.catalog.find(id)?;
                let result = self.catalog.remove(id);
                if self.catalog.find(id).is_err() {
                    self.changed(Some(id), false);
                    if self.review.as_ref().is_some_and(|r| r.entry.id() == id) {
                        self.review = None;
                    }
                }
                result?;
            }
            "extensions.open" | "extensions.options" => {
                let entry = self.catalog.find(id)?;
                if !entry.runs(
                    args["profile"].as_str().unwrap_or_default(),
                    args["isPrivate"] == true,
                ) {
                    return Err("This extension isn’t enabled here.".into());
                }
                return Ok(json!(
                    entry
                        .page(cmd == "extensions.options")
                        .ok_or("This extension doesn’t have a page to open.")?
                ));
            }
            _ => return Err("Unknown extension command.".into()),
        }
        Ok(json!(true))
    }
}
