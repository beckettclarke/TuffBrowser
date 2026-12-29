//! The reviewed manifest stays intact. WebView2 reads a second copy with the
//! user's limits applied, including to content scripts that declare no hosts.
use super::{Result, firefox, package, save};
use serde_json::{Value, json};
use std::{collections::BTreeSet, fs, path::Path};
use url::Url;

pub(super) const ORIGINAL: &str = "tuff-manifest.json";

pub(super) fn strings(value: &Value) -> impl Iterator<Item = &str> {
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
}

pub(super) fn read(path: &Path) -> Result<Value> {
    if fs::metadata(path)?.len() > 8 << 20 {
        return Err("The manifest is too large.".into());
    }
    let text = fs::read_to_string(path)?;
    let text = text.trim_start_matches('\u{feff}');
    if let Ok(value) = serde_json::from_str(text) {
        return Ok(value);
    }
    // Chromium accepts comments and trailing commas in unpacked manifests.
    // Skip complete strings so URLs and escaped quotes are left intact.
    let mut bytes = text.as_bytes().to_owned();
    let mut comma = None;
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                comma = None;
                i += 1;
                while i < bytes.len() && bytes[i] != b'"' {
                    i += if bytes[i] == b'\\' { 2 } else { 1 };
                }
            }
            b'/' if bytes.get(i + 1) == Some(&b'/') => {
                while i < bytes.len() && !matches!(bytes[i], b'\r' | b'\n') {
                    bytes[i] = b' ';
                    i += 1;
                }
            }
            b'/' if bytes.get(i + 1) == Some(&b'*') => {
                let end = bytes[i + 2..]
                    .windows(2)
                    .position(|b| b == b"*/")
                    .ok_or("Unterminated manifest comment.")?
                    + i
                    + 4;
                bytes[i..end].fill(b' ');
                i = end - 1;
            }
            b',' => comma = Some(i),
            b'}' | b']' => {
                if let Some(index) = comma.take() {
                    bytes[index] = b' ';
                }
            }
            b if b.is_ascii_whitespace() => (),
            _ => comma = None,
        }
        i += 1;
    }
    Ok(serde_json::from_slice(&bytes)?)
}

fn localized(folder: &Path, manifest: &Value, field: &str) -> String {
    let text = manifest[field].as_str().unwrap_or_default();
    if let Some(name) = text
        .strip_prefix("__MSG_")
        .and_then(|s| s.strip_suffix("__"))
        && let Some(locale) = manifest["default_locale"].as_str()
        && locale
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        && let Ok(messages) = read(&folder.join("_locales").join(locale).join("messages.json"))
        && let Some(message) = messages
            .as_object()
            .and_then(|m| m.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)))
            .and_then(|(_, v)| v["message"].as_str())
    {
        return message.into();
    }
    text.to_owned()
}

fn check(manifest: &Value) -> Result<()> {
    if manifest["manifest_version"] != 3
        || manifest["background"].is_object()
            && !manifest["background"]["service_worker"].is_string()
    {
        return Err("This extension can’t run as a Manifest V3 extension in WebView2.".into());
    }
    for key in ["name", "version"] {
        if manifest[key].as_str().is_none_or(|s| s.trim().is_empty()) {
            return Err(format!("The extension is missing its {key}.").into());
        }
    }
    if manifest["version"]
        .as_str()
        .is_none_or(|v| !package::newer(v, "0"))
    {
        return Err("The extension has an invalid version number.".into());
    }
    check_permissions(manifest)
}

fn check_permissions(manifest: &Value) -> Result<()> {
    fn names(items: &Value) -> bool {
        items.as_array().is_some_and(|values| {
            values
                .iter()
                .all(|v| v.as_str().is_some_and(|s| !s.chars().any(char::is_control)))
        })
    }
    for field in [
        "permissions",
        "host_permissions",
        "optional_permissions",
        "optional_host_permissions",
    ] {
        if let Some(value) = manifest.get(field)
            && !names(value)
        {
            return Err("This extension uses an unsupported permission format.".into());
        }
    }
    if let Some(scripts) = manifest.get("content_scripts")
        && !scripts
            .as_array()
            .is_some_and(|a| a.iter().all(|s| names(&s["matches"])))
    {
        return Err("This extension has invalid content script permissions.".into());
    }
    Ok(())
}

#[derive(Clone)]
pub(super) struct Entry {
    pub record: Value,
    pub manifest: Value,
    pub error: Option<String>,
}

impl Entry {
    pub fn read(folder: &Path, record: Value) -> Self {
        let original = folder.join(ORIGINAL);
        let loaded = (|| -> Result<Value> {
            let manifest = read(&if original.is_file() {
                original.clone()
            } else {
                folder.join("manifest.json")
            })?;
            check(&manifest)?;
            let id = package::id(manifest["key"].as_str().ok_or("Missing extension key.")?)?;
            if id != record["id"] {
                return Err("The extension ID has changed.".into());
            }
            if !original.exists() {
                save(&original, &manifest)?;
            }
            Ok(manifest)
        })();
        match loaded {
            Ok(manifest) => Self {
                // Old Firefox conversions used a host bridge and a hidden
                // background page. Keep the verified key for a fresh review.
                error: (record["source"] == "firefox" && !manifest["tuff"]["converted"].is_null())
                    .then(|| {
                        "Check for an update to review this Firefox add-on for WebView2.".into()
                    }),
                record,
                manifest,
            },
            Err(e) => Self {
                record,
                manifest: Value::Null,
                error: Some(e.to_string()),
            },
        }
    }

    pub fn prepare(folder: &Path, key: String, source: &str, path: Option<&Path>) -> Result<Self> {
        Self::prepare_manifest(
            folder,
            key,
            source,
            path,
            read(&folder.join("manifest.json"))?,
        )
    }

    pub fn prepare_manifest(
        folder: &Path,
        key: String,
        source: &str,
        path: Option<&Path>,
        mut manifest: Value,
    ) -> Result<Self> {
        if firefox::needs_conversion(&manifest, source, path) {
            check_permissions(&manifest)?;
            firefox::convert(folder, &mut manifest)?;
        }
        check(&manifest)?;
        let id = package::id(&key)?;
        if id == super::SHIELD {
            return Err("This ID belongs to Tuff Shield.".into());
        }
        manifest["key"] = json!(key);
        let fields = manifest.as_object_mut().ok_or("Missing manifest.")?;
        fields.remove("update_url");
        let name = localized(folder, &manifest, "name");
        if name.trim().is_empty()
            || name.chars().count() > 160
            || name.chars().any(|c| {
                c.is_control() || matches!(c, '\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
            })
        {
            return Err("The extension has an invalid name.".into());
        }
        let record = json!({
            "id":id, "name":name, "source":source, "version":manifest["version"],
            "versionName":manifest["version_name"], "description":localized(folder,&manifest,"description"),
            "enabled":true, "fileAccess":false, "path":path,
        });
        save(&folder.join(ORIGINAL), &manifest)?;
        Ok(Self {
            record,
            manifest,
            error: None,
        })
    }

    pub fn id(&self) -> &str {
        self.record["id"].as_str().unwrap_or_default()
    }

    pub fn runs(&self, profile: &str, private: bool) -> bool {
        if self.error.is_some() || !self.record["enabled"].as_bool().unwrap_or(true) {
            return false;
        }
        if private && self.record["allowIncognito"] != true {
            return false;
        }
        let links = &self.record["linkedTo"];
        links.as_array().is_none_or(Vec::is_empty)
            || strings(links).any(|id| {
                id.replace('-', "")
                    .eq_ignore_ascii_case(&profile.replace('-', ""))
            })
    }

    pub fn permissions(&self) -> BTreeSet<&str> {
        strings(&self.manifest["permissions"])
            .chain(
                strings(&self.record["morePermissions"])
                    .filter(|p| strings(&self.manifest["optional_permissions"]).any(|o| &o == p)),
            )
            .collect()
    }

    pub fn review(&self) -> Vec<String> {
        let mut lines = Vec::new();
        let sites: BTreeSet<_> = strings(&self.manifest["host_permissions"])
            .chain(
                self.manifest["content_scripts"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .flat_map(|s| strings(&s["matches"])),
            )
            .collect();
        if sites
            .iter()
            .any(|s| matches!(*s, "<all_urls>" | "*://*/*" | "http://*/*" | "https://*/*"))
        {
            lines.push("Read and change data on all websites".into());
        } else {
            lines.extend(sites.iter().map(|s| format!("Read and change data on {s}")));
        }
        for permission in self.permissions() {
            let text = match permission {
                "tabs" => "See the addresses and titles of open tabs",
                "history" => "Read and change browsing history",
                "activeTab" => "Access the page when you click its button",
                "bookmarks" => "Read and change bookmarks",
                "downloads" => "Manage downloads",
                "scripting" | "userScripts" => "Run scripts on permitted sites",
                "cookies" => "Read and change cookies on permitted sites",
                "declarativeNetRequest" | "declarativeNetRequestWithHostAccess" => {
                    "Block or change network requests"
                }
                "webRequest" | "webNavigation" => "See the requests pages make",
                "management" => "Manage other extensions",
                "clipboardRead" => "Read the clipboard",
                "clipboardWrite" => "Change the clipboard",
                "nativeMessaging" => "Talk to apps on this computer",
                "debugger" => "Inspect and control pages",
                "desktopCapture" | "tabCapture" | "pageCapture" => "Capture what’s on your screen",
                "proxy" => "Change network proxy settings",
                "storage" => "Keep its own data",
                "unlimitedStorage" => "Store data without the usual extension quota",
                "contextMenus" => "Add items to the right-click menu",
                "alarms" => "Run on a schedule",
                "notifications" => "Show notifications",
                "idle" => "See when you’re away from your computer",
                "sidePanel" => "Show a panel beside web pages",
                "declarativeContent" => "Respond to pages that match its rules",
                "declarativeNetRequestFeedback" => "See which network requests matched its rules",
                _ => permission,
            };
            lines.push(text.into());
        }
        lines
    }

    pub fn page(&self, options: bool) -> Option<String> {
        let m = &self.manifest;
        let page = if options {
            m["options_ui"]["page"]
                .as_str()
                .or_else(|| m["options_page"].as_str())
        } else {
            m["action"]["default_popup"]
                .as_str()
                .or_else(|| m["side_panel"]["default_path"].as_str())
        }?;
        self.page_url(page)
    }

    fn page_url(&self, page: &str) -> Option<String> {
        if page.is_empty() || page.contains(['\\', ':']) || page.starts_with("//") {
            return None;
        }
        let url = Url::parse(&format!("chrome-extension://{}/", self.id()))
            .ok()?
            .join(page)
            .ok()?;
        (url.scheme() == "chrome-extension" && url.host_str() == Some(self.id()))
            .then(|| url.to_string())
    }

    pub fn summary(&self) -> Value {
        let mut item = self.record.clone();
        if let Some(fields) = item.as_object_mut() {
            fields.remove("path");
            fields.remove("granted");
        }
        item["permissions"] = json!(self.permissions());
        item["optionsPage"] = json!(self.page(true));
        item["popup"] = json!(self.page(false));
        item["panel"] = json!(
            self.manifest["side_panel"]["default_path"]
                .as_str()
                .and_then(|path| self.page_url(path))
        );
        item["siteAccess"] = json!(self.access());
        item["error"] = json!(self.error);
        item
    }

    fn access(&self) -> &'static str {
        // Older Windows records used the enum's integer value.
        let value = &self.record["siteAccess"];
        if value.is_null() || value == "all" || value == 0 {
            "all"
        } else if value == "specific" || value == 1 {
            "specific"
        } else {
            "none"
        }
    }

    pub fn set(&mut self, key: &str, value: &Value) -> Result<()> {
        let valid = match key {
            "enabled" | "pinned" | "allowIncognito" | "fileAccess" => value.is_boolean(),
            "siteAccess" => matches!(value.as_str(), Some("all" | "none" | "specific")),
            "deniedPermissions" | "allowedSites" | "linkedTo" => {
                value.as_array().is_some_and(|a| {
                    a.iter().all(|p| {
                        p.as_str().is_some_and(|s| match key {
                            "allowedSites" => allowed_site(s).is_some(),
                            "linkedTo" => uuid::Uuid::parse_str(s).is_ok(),
                            _ => self.permissions().contains(s),
                        })
                    })
                })
            }
            _ => false,
        };
        if !valid {
            return Err("Invalid extension setting.".into());
        }
        self.record[key] = value.clone();
        Ok(())
    }

    fn restrict(&self, pattern: &str) -> Vec<String> {
        if self.access() == "none" {
            return Vec::new();
        }
        if self.access() == "specific" {
            return strings(&self.record["allowedSites"])
                .filter_map(|site| intersection(pattern, site))
                .collect();
        }
        if self.record["fileAccess"] == false {
            if pattern == "<all_urls>" {
                return vec!["http://*/*".into(), "https://*/*".into()];
            }
            if pattern.starts_with("file:") {
                return Vec::new();
            }
        }
        vec![pattern.into()]
    }

    pub fn limited(&self) -> Value {
        let mut m = self.manifest.clone();
        let Some(fields) = m.as_object_mut() else {
            return Value::Null;
        };
        // Optional API and site grants must never be added without an explicit decision.
        fields.remove("optional_permissions");
        fields.remove("optional_host_permissions");
        fields.remove("update_url");
        let allowed = self
            .permissions()
            .into_iter()
            .filter(|p| !strings(&self.record["deniedPermissions"]).any(|d| d == *p))
            .filter(|p| {
                self.access() == "all" || !matches!(*p, "activeTab" | "declarativeNetRequest")
            })
            .collect::<Vec<_>>();
        if !allowed.iter().any(|p| {
            matches!(
                *p,
                "declarativeNetRequest" | "declarativeNetRequestWithHostAccess"
            )
        }) {
            fields.remove("declarative_net_request");
        }
        fields.insert("permissions".into(), json!(allowed));
        let hosts: BTreeSet<_> =
            strings(&self.manifest["host_permissions"])
                .chain(strings(&self.record["moreSites"]).filter(|p| {
                    strings(&self.manifest["optional_host_permissions"]).any(|o| &o == p)
                }))
                .flat_map(|p| self.restrict(p))
                .collect();
        fields.insert("host_permissions".into(), json!(hosts));
        if let Some(scripts) = fields
            .get_mut("content_scripts")
            .and_then(Value::as_array_mut)
        {
            scripts.retain_mut(|script| {
                let matches: BTreeSet<_> = strings(&script["matches"])
                    .flat_map(|p| self.restrict(p))
                    .collect();
                if matches.is_empty() {
                    return false;
                }
                script["matches"] = json!(matches);
                true
            });
            if scripts.is_empty() {
                fields.remove("content_scripts");
            }
        }
        m
    }

    pub fn write(&self, folder: &Path) -> Result<()> {
        if let Some(error) = &self.error {
            return Err(error.clone().into());
        }
        let path = folder.join("manifest.json");
        let limited = self.limited();
        if read(&path).ok().as_ref() != Some(&limited) {
            save(&path, &limited)?;
        }
        Ok(())
    }
}

// A selected site may narrow a manifest pattern, never widen its scheme,
// domain or path. Only whole-site grants are meaningful to Chromium.
fn allowed_site(input: &str) -> Option<(&str, &str)> {
    let (scheme, host) = input
        .trim()
        .split_once("://")
        .unwrap_or(("*", input.trim()));
    if !matches!(scheme, "*" | "http" | "https") {
        return None;
    }
    let host = host
        .strip_suffix("/*")
        .or_else(|| host.strip_suffix('/'))
        .unwrap_or(host);
    let name = host.strip_prefix("*.").unwrap_or(host);
    if name.is_empty()
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return None;
    }
    Some((scheme, host))
}

fn covers(a: &str, b: &str) -> bool {
    a == "*"
        || a == b
        || a.strip_prefix("*.").is_some_and(|root| {
            let b = b.strip_prefix("*.").unwrap_or(b);
            b == root || b.strip_suffix(root).is_some_and(|s| s.ends_with('.'))
        })
}

fn intersection(pattern: &str, allowed: &str) -> Option<String> {
    let (limit, site) = allowed_site(allowed)?;
    let pattern = if pattern == "<all_urls>" {
        "*://*/*"
    } else {
        pattern
    };
    let (scheme, rest) = pattern.split_once("://")?;
    let (host, path) = rest.split_once('/')?;
    if !matches!(scheme, "*" | "http" | "https") {
        return None;
    }
    let protocol = if scheme == "*" {
        limit
    } else if limit == "*" || scheme == limit {
        scheme
    } else {
        return None;
    };
    let domain = if covers(host, site) {
        site
    } else if covers(site, host) {
        host
    } else {
        return None;
    };
    Some(format!("{protocol}://{domain}/{path}"))
}
