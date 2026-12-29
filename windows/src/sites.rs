//! Site choices on the UI thread. Permissions are scoped to an HTTP(S) origin.
//! Incognito may override the saved choice, but never writes its own to disk.
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    rc::Rc,
};
use url::Url;

mod mods;
#[cfg(test)]
mod tests;
#[cfg(windows)]
mod web;

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default)]
struct Options {
    #[serde(skip_serializing_if = "Option::is_none")]
    zoom: Option<f64>,
    #[serde(skip)]
    zoom_reset: bool,
    permissions: BTreeMap<String, String>,
    #[serde(flatten)]
    extra: BTreeMap<String, Value>,
}
type Choices = BTreeMap<String, Options>;

fn origin(url: &str) -> Option<String> {
    let url = Url::parse(url).ok()?;
    matches!(url.scheme(), "http" | "https").then(|| url.origin().ascii_serialization())
}

// Keep the previous file (and in-memory choices) on a failed write. Don't
// overwrite a damaged file with an empty list when the next site asks.
struct Store<T> {
    path: PathBuf,
    data: RefCell<T>,
    read_error: Option<String>,
}
impl<T: Default + DeserializeOwned + Serialize> Store<T> {
    fn open(path: PathBuf) -> Self {
        let result = match fs::read(&path) {
            Ok(bytes) => {
                serde_json::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes))
                    .map_err(|e| e.to_string())
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(T::default()),
            Err(e) => Err(e.to_string()),
        };
        let (data, read_error) = match result {
            Ok(data) => (data, None),
            Err(err) => (T::default(), Some(err)),
        };
        Self {
            path,
            data: RefCell::new(data),
            read_error,
        }
    }

    fn check(&self) -> Result<(), String> {
        match &self.read_error {
            Some(reason) => Err(format!("Couldn’t read {}. {reason}", self.path.display())),
            None => Ok(()),
        }
    }

    fn save(&self, data: T) -> Result<(), String> {
        self.check()?;
        let dir = self.path.parent().unwrap_or(Path::new("."));
        fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        let mut tmp = tempfile::NamedTempFile::new_in(dir).map_err(|e| e.to_string())?;
        serde_json::to_writer(&mut tmp, &data).map_err(|e| e.to_string())?;
        tmp.persist(&self.path).map_err(|e| e.to_string())?;
        self.data.replace(data);
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Policy {
    remember: bool,
    block_location: bool,
    block_popups: bool,
    autoplay: &'static str,
    fraud_warnings: bool,
    block_trackers: bool,
}

impl Policy {
    fn read(settings: &Value) -> Self {
        let p = &settings["privacy"];
        Self {
            remember: p["rememberMediaPermissions"].as_bool().unwrap_or(true),
            block_popups: p["blockPopups"] != false,
            block_location: p["blockLocationRequests"].as_bool().unwrap_or(false),
            autoplay: match p["autoplay"].as_str() {
                Some("muted") => "muted",
                Some("never") => "never",
                _ => "allow",
            },
            fraud_warnings: p["fraudWarnings"].as_bool().unwrap_or(true),
            block_trackers: p["blockCrossSiteCookies"].as_bool().unwrap_or(true),
        }
    }
}

struct State {
    saved: Store<Choices>,
    private: RefCell<Choices>,
    policy: std::cell::Cell<Policy>,
    mods: Store<Vec<mods::SiteMod>>,
    #[cfg(windows)]
    pages: RefCell<Vec<std::rc::Weak<web::Page>>>,
}

#[derive(Clone)]
pub struct Sites(Rc<State>);

impl Sites {
    pub fn new(data: &Path) -> Self {
        Self(Rc::new(State {
            saved: Store::open(data.join("sites.json")),
            private: RefCell::default(),
            policy: Policy::read(&Value::Null).into(),
            mods: Store::open(data.join("site-mods.json")),
            #[cfg(windows)]
            pages: RefCell::default(),
        }))
    }

    pub fn configure(&self, settings: &Value) {
        let next = Policy::read(settings);
        if self.0.policy.replace(next) != next {
            self.refresh();
        }
    }

    fn refresh(&self) {
        #[cfg(windows)]
        self.each_page(|page| {
            let _ = page.configure(self);
        });
    }

    pub fn forget_private(&self) {
        self.0.private.borrow_mut().clear();
        self.refresh();
    }

    pub fn get(&self, url: &str, key: &str, private: bool) -> Option<String> {
        let site = origin(url)?;
        if private
            && let Some(value) = self
                .0
                .private
                .borrow()
                .get(&site)
                .and_then(|o| o.permissions.get(key))
        {
            return (!value.is_empty()).then(|| value.clone());
        }
        self.0
            .saved
            .data
            .borrow()
            .get(&site)?
            .permissions
            .get(key)
            .cloned()
    }

    pub fn zoom(&self, url: &str, private: bool) -> Option<f64> {
        let site = origin(url)?;
        if private
            && let Some(options) = self.0.private.borrow().get(&site)
            && (options.zoom_reset || options.zoom.is_some())
        {
            return options.zoom;
        }
        self.0.saved.data.borrow().get(&site)?.zoom
    }

    pub fn page_zoom(&self, settings: &Value, url: &str, private: bool) -> f64 {
        self.zoom(url, private)
            .or_else(|| settings["advanced"]["defaultZoom"].as_f64())
            .unwrap_or(1.0)
            .clamp(0.25, 5.0)
    }

    pub fn set_zoom(&self, url: &str, zoom: Option<f64>, private: bool) -> Result<(), String> {
        if zoom.is_some_and(|z| !z.is_finite()) {
            return Err("Invalid zoom level.".into());
        }
        self.set(url, "zoom", &json!(zoom), private)
    }

    pub fn automatic_popups(&self, url: &str, private: bool) -> bool {
        self.decision(url, "popups", private)
            .unwrap_or(!self.0.policy.get().block_popups)
    }

    fn decision(&self, url: &str, key: &str, private: bool) -> Option<bool> {
        match self.get(url, key, private).as_deref() {
            Some("allow") => Some(true),
            Some("block") => Some(false),
            _ if key == "geolocation" && self.0.policy.get().block_location => Some(false),
            _ => None,
        }
    }

    fn set(&self, site: &str, key: &str, value: &Value, private: bool) -> Result<(), String> {
        let site = origin(site).ok_or("Enter an HTTP or HTTPS address.")?;
        let reset = value.is_null() || matches!(value.as_str(), Some("" | "default" | "ask"));
        let mut options = if private {
            self.0.private.borrow().get(&site).cloned()
        } else {
            self.0.saved.data.borrow().get(&site).cloned()
        }
        .unwrap_or_default();
        if key == "zoom" {
            options.zoom_reset = private && reset;
            options.zoom = if reset {
                None
            } else {
                Some(
                    value
                        .as_f64()
                        .filter(|v| (0.25..=5.0).contains(v))
                        .ok_or("Invalid zoom level.")?,
                )
            };
        } else if reset {
            if private {
                // A reset here must shadow a permanent choice.
                options.permissions.insert(key.into(), String::new());
            } else {
                options.permissions.remove(key);
            }
        } else {
            let v = value.as_str().ok_or("Invalid site setting.")?;
            let valid = match key {
                "autoplay" => matches!(v, "allow" | "muted" | "never"),
                "userAgent" => {
                    matches!(v, "safari" | "chrome" | "firefox" | "macSafari" | "custom")
                }
                "customUserAgent" => v.len() <= 32768 && !v.chars().any(char::is_control),
                "camera" | "microphone" | "geolocation" | "notifications" | "clipboard"
                | "downloads" | "files" | "fonts" | "midi" | "windows" | "network" | "sensors"
                | "javascript" | "popups" | "neverSleep" | "images" | "sound" => {
                    matches!(v, "allow" | "block")
                }
                // Keep settings imported from a Mac intact, but WebView2
                // cannot enforce a cookie policy for one origin.
                "cookies" => {
                    return Err("Per-site cookie controls are unavailable on Windows.".into());
                }
                _ => {
                    key.strip_prefix("app:").is_some_and(|s| {
                        Url::parse(&format!("{s}:")).is_ok_and(|u| u.scheme() == s)
                    }) && matches!(v, "allow" | "block")
                }
            };
            if !valid {
                return Err("Invalid site setting.".into());
            }
            options.permissions.insert(key.into(), v.into());
        }
        if private {
            self.0.private.borrow_mut().insert(site, options);
        } else {
            let mut all = self.0.saved.data.borrow().clone();
            if options.zoom.is_none() && options.permissions.is_empty() && options.extra.is_empty()
            {
                all.remove(&site);
            } else {
                all.insert(site, options);
            }
            self.0.saved.save(all)?;
        }
        if matches!(key, "autoplay" | "images" | "sound") {
            self.refresh();
        }
        Ok(())
    }

    /// Called only by the settings host. A page can never send these commands.
    pub fn service(&self, method: &str, params: &Value) -> Result<Value, String> {
        if method.starts_with("sites.mods.") {
            return self.mods_service(method, params);
        }
        self.0.saved.check()?;
        let site = || {
            params["origin"]
                .as_str()
                .and_then(origin)
                .ok_or("Enter an HTTP or HTTPS address.")
        };
        match method {
            "sites.list" => Ok(Value::Array(self.0.saved.data.borrow().iter().map(|(site, o)| {
                json!({"origin":site, "permissions":o.permissions, "zoom":o.zoom})
            }).collect())),
            "sites.set" => {
                self.set(&site()?, params["key"].as_str().ok_or("Missing setting.")?, params.get("value").ok_or("Missing value.")?, false)?;
                Ok(Value::Bool(true))
            }
            "sites.remove" => {
                let mut all = self.0.saved.data.borrow().clone();
                if all.remove(&site()?).is_some() {
                    self.0.saved.save(all)?;
                    self.refresh();
                }
                Ok(Value::Bool(true))
            }
            _ => Err("Unknown site settings request.".into()),
        }
    }
}

#[cfg(any(windows, test))]
fn limited(message: &str) -> String {
    let mut chars = message.chars();
    let mut value: String = chars.by_ref().take(3000).collect();
    if chars.next().is_some() {
        value.push('…');
    }
    value
}

#[cfg(any(windows, test))]
impl Sites {
    // Resolve the top-level site's policy before installing any page hooks.
    // Only autoplay values go into this script, never other permissions.
    fn autoplay_script(&self, private: bool) -> String {
        let usual = self.0.policy.get().autoplay;
        let mut choices = BTreeMap::new();
        for entries in [&self.0.saved.data, &self.0.private]
            .into_iter()
            .take(1 + usize::from(private))
        {
            for (site, item) in entries.borrow().iter() {
                if let Some(value) = item.permissions.get("autoplay") {
                    if value != usual && matches!(value.as_str(), "allow" | "muted" | "never") {
                        choices.insert(site.clone(), value.clone());
                    } else {
                        choices.remove(site);
                    }
                }
            }
        }
        if choices.is_empty() && usual == "allow" {
            return String::new();
        }
        format!(
            "({})(({})[location.ancestorOrigins?.length ? location.ancestorOrigins[location.ancestorOrigins.length - 1] : location.origin] ?? '{}');",
            include_str!("sites/autoplay.js"),
            json!(choices),
            usual
        )
    }
}
