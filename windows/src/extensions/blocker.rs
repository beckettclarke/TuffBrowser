//! Chromium applies the network rules. Tuff only talks to the built-in
//! extensions when a profile opens or the user's settings change.
use super::{Result, SHIELD, manifest::strings, package, replace_folder, save, write};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const LATEST: &str = "https://api.github.com/repos/uBlockOrigin/uBOL-home/releases/latest";
const RELEASES: &str = "https://github.com/uBlockOrigin/uBOL-home/releases/download/";
pub(super) const FOLDER: &str = "ublock-lite";
const NEXT: &str = "ublock-lite.next";
const REFRESH: Duration = Duration::from_secs(12 * 3600);
const RETRY: Duration = Duration::from_secs(5 * 60);
const REGIONS: &[(&str, &str)] = &[
    ("de", "deu-0"),
    ("fr", "fra-0"),
    ("es", "spa-0"),
    ("es-pt", "spa-1"),
    ("it", "ita-0"),
    ("nl", "nld-0"),
    ("pl", "pol-0"),
    ("cs", "cze-0"),
    ("nordic", "nor-0"),
    ("sv", "swe-1"),
    ("ru", "rus-0"),
    ("uk", "ukr-0"),
    ("tr", "tur-0"),
    ("zh", "chn-0"),
    ("ja", "jpn-1"),
    ("ko", "kor-1"),
];

// Form filling runs on explicit request in an isolated world. The blocker
// only needs the bundled rule, GPC and font controls.
fn shield(root: &Path) -> Result<()> {
    let mut manifest: Value = serde_json::from_str(include_str!("../../Shield/manifest.json"))?;
    if package::id(manifest["key"].as_str().ok_or("Missing Shield key.")?)? != SHIELD {
        return Err("Unexpected Tuff Shield ID.".into());
    }
    manifest.as_object_mut().unwrap().remove("content_scripts");
    manifest["permissions"] = json!(["declarativeNetRequest", "fontSettings", "scripting"]);
    manifest["description"] = json!("Tuff’s privacy and font settings.");
    let folder = root.join("Shield");
    fs::create_dir_all(&folder)?;
    for (name, text) in [
        ("app.html", include_str!("../../Shield/app.html")),
        ("app.js", include_str!("../../Shield/app.js")),
        ("gpc.js", include_str!("../../Shield/gpc.js")),
    ] {
        let file = folder.join(name);
        if fs::read_to_string(&file).as_deref().ok() != Some(text) {
            write(&file, text.as_bytes())?;
        }
    }
    let path = folder.join("manifest.json");
    if fs::read(&path).ok().as_deref() != Some(&serde_json::to_vec(&manifest)?) {
        save(&path, &manifest)?;
    }
    Ok(())
}

fn version(folder: &Path) -> Option<String> {
    let value: Value =
        serde_json::from_slice(&fs::read(folder.join("manifest.json")).ok()?).ok()?;
    if value["manifest_version"] != 3
        || !folder.join("web_accessible_resources/noop.html").is_file()
    {
        return None;
    }
    Some(value["version"].as_str()?.to_owned())
}

fn refresh(root: &Path, installed: Option<&str>) -> Result<bool> {
    let release: Value = serde_json::from_slice(&package::fetch(LATEST, 2 << 20)?)?;
    let tag = release["tag_name"]
        .as_str()
        .ok_or("Missing blocker version.")?;
    let check = root.join("ublock-lite.checked");
    if installed == Some(tag) || version(&root.join(NEXT)).as_deref() == Some(tag) {
        write(&check, tag.as_bytes())?;
        return Ok(false);
    }
    let asset = release["assets"]
        .as_array()
        .and_then(|a| {
            a.iter().find(|v| {
                v["name"]
                    .as_str()
                    .is_some_and(|s| s.ends_with(".chromium.zip"))
            })
        })
        .ok_or("The release has no Chromium package.")?;
    let url = asset["browser_download_url"]
        .as_str()
        .filter(|s| s.starts_with(RELEASES))
        .ok_or("Unexpected blocker download address.")?;
    let bytes = package::fetch(url, 128 << 20)?;
    if asset["digest"] != format!("sha256:{:x}", Sha256::digest(&bytes)) {
        return Err("The downloaded blocker doesn’t match its release.".into());
    }
    let staged = tempfile::tempdir_in(root)?;
    package::unzip(&bytes, staged.path())?;
    if version(staged.path()).as_deref() != Some(tag) {
        return Err("The blocker package has an unexpected version.".into());
    }
    // Chromium reads the folder throughout the session. Replace an installed
    // version at the next start, when its files are no longer in use.
    let target = root.join(if installed.is_some() { NEXT } else { FOLDER });
    replace_folder(staged.path(), &target, || Ok(()))?;
    let _ = write(&check, tag.as_bytes());
    Ok(installed.is_none())
}

pub(super) struct Blocker {
    pub version: Option<String>,
    pub shield: bool,
    pub options: Value,
    pub rules: Value,
    pub error: Option<String>,
    download: Option<JoinHandle<std::result::Result<bool, String>>>,
    check_at: Instant,
}

impl Blocker {
    pub fn new(root: &Path) -> Self {
        let installed = root.join(FOLDER);
        let next = root.join(NEXT);
        if version(&next).is_some()
            && let Err(e) = replace_folder(&next, &installed, || Ok(()))
        {
            eprintln!("Couldn’t update uBlock Origin Lite: {e}");
        }
        let version = version(&installed);
        let wait = if version.is_some() {
            fs::metadata(root.join("ublock-lite.checked"))
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.elapsed().ok())
                .map(|age| REFRESH.saturating_sub(age))
                .unwrap_or_default()
        } else {
            Duration::ZERO
        };
        let error = shield(root).err().map(|e| e.to_string());
        Self {
            version,
            shield: error.is_none(),
            options: Value::Null,
            rules: Value::Null,
            error,
            download: None,
            check_at: Instant::now() + wait,
        }
    }

    pub fn enabled(&self) -> bool {
        self.options["on"] == true
    }

    pub fn configure(&mut self, settings: &Value, filters: &str) -> bool {
        let privacy = &settings["privacy"];
        let mut lists = REGIONS
            .iter()
            .filter(|(code, _)| strings(&privacy["regionalFilterLists"]).any(|id| id == *code))
            .map(|(_, id)| *id)
            .collect::<Vec<_>>();
        if settings["mods"]["hideCookieBanners"] == true {
            lists.push("annoyances-cookies");
        }
        let options = json!({
            "on": privacy["blockAds"].as_bool().unwrap_or(true),
            "allowed":strings(&privacy["adBlockAllowlist"]).collect::<BTreeSet<_>>(),
            "lists":lists,
        });
        let gpc = privacy["globalPrivacyControl"] == true;
        let rules = json!({
            "size":settings["advanced"]["minimumFontSize"].as_f64().unwrap_or_default().clamp(0.,72.).round() as u32,
            "gpc":gpc,
        });
        let changed = self.options["on"] != options["on"]
            || self.options["allowed"] != options["allowed"]
            || self.options["lists"] != options["lists"]
            || self.rules != rules
            || self.filters() != filters;
        if changed {
            self.options = options;
            self.rules = rules;
            self.set_filters(filters);
        }
        changed
    }

    pub fn filters(&self) -> &str {
        self.options["mine"].as_str().unwrap_or_default()
    }

    pub fn set_filters(&mut self, filters: &str) {
        self.options["mine"] = json!(filters);
        self.options["hidden"] = hidden(filters);
    }

    pub fn tick(&mut self, root: &Path) -> bool {
        if self.download.as_ref().is_some_and(JoinHandle::is_finished) {
            match self
                .download
                .take()
                .unwrap()
                .join()
                .unwrap_or_else(|_| Err("The blocker download stopped.".into()))
            {
                Ok(first) => {
                    self.check_at = Instant::now() + REFRESH;
                    self.error = None;
                    if first {
                        self.version = version(&root.join(FOLDER));
                        return true;
                    }
                }
                Err(e) => {
                    self.check_at = Instant::now() + RETRY;
                    eprintln!("Couldn’t update uBlock Origin Lite: {e}");
                    self.error = Some(e);
                }
            }
        }
        if self.enabled() && self.download.is_none() && Instant::now() >= self.check_at {
            let root = root.to_owned();
            let installed = self.version.clone();
            self.download = Some(thread::spawn(move || {
                refresh(&root, installed.as_deref()).map_err(|e| e.to_string())
            }));
        }
        false
    }
}

// WebView2 doesn't expose the switch for user scripts. Plain CSS selectors
// can also be sent through uBOL's built-in custom hiding API.
fn hidden(filters: &str) -> Value {
    let mut sites = BTreeMap::<&str, BTreeSet<&str>>::new();
    for line in filters.lines() {
        let Some((site, css)) = line.trim().split_once("##") else {
            continue;
        };
        if !site.contains('.')
            || !site.split('.').all(|label| {
                !label.is_empty()
                    && label
                        .bytes()
                        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
            })
            || css.is_empty()
            || css.starts_with(['+', '^'])
            || css.contains(['{', '}'])
            || [
                "has-text",
                "upward",
                "xpath",
                "style",
                "remove",
                "matches-",
                "min-text",
                "others",
                "watch-attr",
            ]
            .iter()
            .any(|name| css.contains(&format!(":{name}")))
        {
            continue;
        }
        sites.entry(site).or_default().insert(css);
    }
    json!(sites.into_iter().collect::<Vec<_>>())
}
