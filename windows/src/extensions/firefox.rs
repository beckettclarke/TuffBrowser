//! Firefox Add-ons distributes XPIs, not CRXs. Mozilla's HTTPS listing binds
//! a slug and immutable add-on GUID to a SHA-256 digest. WebView2 still needs
//! its own stable public key, generated here and reused only for this add-on.
use super::{Entry, Result, manifest::strings, package};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{fs, io::Write, path::Path};
use url::Url;

const MISMATCH: &str = "The download doesn’t match the Firefox Add-ons listing.";

fn mozilla(url: &Url) -> bool {
    url.scheme() == "https"
        && url.host_str() == Some("addons.mozilla.org")
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
}

fn valid_slug(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 256
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-'))
}

pub(super) fn slug(url: &Url) -> Option<String> {
    if !mozilla(url) {
        return None;
    }
    let parts: Vec<_> = url.path().trim_matches('/').split('/').collect();
    let name = match parts.as_slice() {
        ["firefox", "addon", name, ..] | [_, "firefox", "addon", name, ..] => *name,
        _ => return None,
    };
    if name.contains(['&', '=', '+']) {
        return None;
    }
    let (decoded, _) = url::form_urlencoded::parse(name.as_bytes()).next()?;
    valid_slug(&decoded).then(|| decoded.to_lowercase())
}

pub(super) struct Addon {
    slug: String,
    key: Option<String>,
    guid: Option<String>,
}

struct Listing {
    guid: String,
    version: String,
    url: Url,
    hash: String,
}

impl Addon {
    pub fn new(slug: String) -> Self {
        Self {
            slug,
            key: None,
            guid: None,
        }
    }

    pub fn installed(entry: &Entry) -> Result<Self> {
        let slug = entry.record["storeId"]
            .as_str()
            .filter(|s| valid_slug(s))
            .ok_or("Choose the Firefox Add-ons page again.")?;
        Ok(Self {
            slug: slug.to_owned(),
            key: Some(
                entry.manifest["key"]
                    .as_str()
                    .ok_or("Missing extension key.")?
                    .to_owned(),
            ),
            guid: entry.record["storeGuid"].as_str().map(str::to_owned),
        })
    }

    fn listing(&self, about: &Value) -> Result<Listing> {
        if about["type"] != "extension"
            || about["status"] != "public"
            || about["is_disabled"] != false
        {
            return Err(
                "Choose a published Firefox extension. Themes and other add-ons aren’t supported."
                    .into(),
            );
        }
        let guid = about["guid"]
            .as_str()
            .filter(|s| !s.is_empty())
            .ok_or(MISMATCH)?;
        if about["slug"] != self.slug || self.guid.as_ref().is_some_and(|g| g != guid) {
            return Err(MISMATCH.into());
        }
        let current = &about["current_version"];
        let version = current["version"]
            .as_str()
            .filter(|v| package::newer(v, "0"))
            .ok_or("This add-on’s version number isn’t supported by WebView2.")?;
        let file = &current["file"];
        let url = Url::parse(file["url"].as_str().ok_or(MISMATCH)?)?;
        let hash = file["hash"]
            .as_str()
            .and_then(|h| h.strip_prefix("sha256:"))
            .filter(|h| h.len() == 64 && h.bytes().all(|c| c.is_ascii_hexdigit()))
            .ok_or(MISMATCH)?;
        if file["status"] != "public"
            || !mozilla(&url)
            || !url.path().starts_with("/firefox/downloads/file/")
            || !url.path().ends_with(".xpi")
        {
            return Err(MISMATCH.into());
        }
        Ok(Listing {
            guid: guid.to_owned(),
            version: version.to_owned(),
            url,
            hash: hash.to_owned(),
        })
    }

    pub fn fetch(self, folder: &Path, installed: Option<&str>) -> Result<Option<Entry>> {
        // Neither the trusted hash nor the package may be redirected off AMO.
        let agent = package::client(0);
        let get = |url: &str, limit| -> Result<Vec<u8>> {
            let mut response = agent.get(url).call()?;
            if response.status() != 200 {
                return Err("Firefox Add-ons didn’t return an extension.".into());
            }
            Ok(response
                .body_mut()
                .with_config()
                .limit(limit)
                .read_to_vec()?)
        };
        let mut api = Url::parse("https://addons.mozilla.org/api/v5/addons/addon/")?;
        api.path_segments_mut()
            .unwrap()
            .pop_if_empty()
            .push(&self.slug)
            .push("");
        let listing = self.listing(&serde_json::from_slice(&get(api.as_str(), 4 << 20)?)?)?;
        if installed.is_some_and(|v| !package::newer(&listing.version, v)) {
            return Ok(None);
        }
        let archive = get(listing.url.as_str(), package::DOWNLOAD)?;
        self.unpack(folder, listing, &archive).map(Some)
    }

    fn unpack(self, folder: &Path, listing: Listing, archive: &[u8]) -> Result<Entry> {
        if !archive.starts_with(b"PK") || format!("{:x}", Sha256::digest(archive)) != listing.hash {
            return Err(MISMATCH.into());
        }
        package::unzip(archive, folder)?;
        let manifest = super::manifest::read(&folder.join("manifest.json"))?;
        if manifest["version"] != listing.version
            || ["browser_specific_settings", "applications"]
                .iter()
                .any(|field| {
                    let id = &manifest[field]["gecko"]["id"];
                    !id.is_null() && id != &listing.guid
                })
        {
            return Err(MISMATCH.into());
        }
        let key = match self.key {
            Some(key) => key,
            None => package::new_key()?,
        };
        let mut entry = Entry::prepare_manifest(folder, key, "firefox", None, manifest)?;
        entry.record["storeId"] = json!(self.slug);
        entry.record["storeGuid"] = json!(listing.guid);
        Ok(entry)
    }
}

pub(super) fn needs_conversion(m: &Value, source: &str, path: Option<&Path>) -> bool {
    // Native Chromium MV3 packages sometimes also ship Firefox metadata.
    if matches!(source, "chrome" | "edge")
        && m["manifest_version"] == 3
        && (m["background"].is_null() || m["background"]["service_worker"].is_string())
    {
        return false;
    }
    source == "firefox"
        || path
            .and_then(Path::extension)
            .is_some_and(|e| e.eq_ignore_ascii_case("xpi"))
        || m["manifest_version"] == 2
        || m.get("browser_specific_settings").is_some()
        || m.get("applications").is_some()
        || m.get("sidebar_action").is_some()
        || m["background"].get("scripts").is_some()
        || m["background"].get("page").is_some()
}

const COMPAT: &str = "tuff-compat.js";
const WORKER: &str = "tuff-worker.js";

// Only unpacked regular files may be imported. Never resolve a manifest
// string as a remote URL or accept URL escapes with a different path meaning.
fn resource<'a>(folder: &Path, name: &'a str) -> Result<&'a str> {
    let path = name
        .strip_prefix('/')
        .or_else(|| name.strip_prefix("./"))
        .unwrap_or(name);
    if path.contains(['%', '?', '#'])
        || path.chars().any(char::is_control)
        || !path.split('/').all(package::valid_name)
        || !folder.join(path).is_file()
    {
        return Err("An extension script or page is missing or isn’t a local package file.".into());
    }
    Ok(path)
}

fn create(folder: &Path, name: &str, contents: &str) -> Result<()> {
    let mut file = fs::File::create_new(folder.join(name))?;
    file.write_all(contents.as_bytes())?;
    Ok(())
}

fn background(folder: &Path, bg: &mut Value) -> Result<()> {
    let module = match bg.get("type").and_then(Value::as_str) {
        Some("module") => true,
        Some("classic") | None => false,
        _ => return Err("This add-on needs an unsupported type of background script.".into()),
    };
    let (worker, files) = if let Some(script) = bg.get("service_worker") {
        // Dual-target packages supply a native worker for Chromium. Keep
        // relative imports working by putting our wrapper beside it.
        let path = resource(folder, script.as_str().ok_or("Invalid service worker.")?)?;
        let worker = match path.rsplit_once('/') {
            Some((dir, _)) => format!("{dir}/{WORKER}"),
            None => WORKER.to_owned(),
        };
        (worker, vec![path])
    } else {
        if bg.get("page").is_some() || bg["persistent"] == true {
            return Err("WebView2 can’t keep an extension background page open. Choose an add-on that supports a service worker.".into());
        }
        let scripts = bg["scripts"]
            .as_array()
            .filter(|a| !a.is_empty())
            .ok_or("This add-on has no usable background scripts.")?;
        let files = scripts
            .iter()
            .map(|s| resource(folder, s.as_str().ok_or("Invalid background script.")?))
            .collect::<Result<Vec<_>>>()?;
        (WORKER.to_owned(), files)
    };
    let mut code = String::new();
    for file in std::iter::once(COMPAT).chain(files) {
        let name = serde_json::to_string(&format!("/{file}"))?;
        if module {
            code.push_str(&format!("import {name};\n"));
        } else {
            code.push_str(&format!("importScripts({name});\n"));
        }
    }
    create(folder, &worker, &code)?;
    *bg = json!({"service_worker":worker});
    if module {
        bg["type"] = json!("module");
    }
    Ok(())
}

fn pages(folder: &Path, m: &Value) -> Result<()> {
    let mut seen = std::collections::HashSet::new();
    for page in [
        &m["action"]["default_popup"],
        &m["options_ui"]["page"],
        &m["options_page"],
        &m["side_panel"]["default_path"],
    ]
    .into_iter()
    .filter_map(Value::as_str)
    .filter(|s| !s.is_empty())
    {
        let name = resource(folder, page.split(['?', '#']).next().unwrap_or_default())?;
        let path = folder.join(name);
        if !path
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("html") || ext.eq_ignore_ascii_case("htm"))
        {
            return Err("Only packaged HTML pages can be opened by this extension.".into());
        }
        if !seen.insert(path.clone()) {
            continue;
        }
        if fs::metadata(&path)?.len() > 8 << 20 {
            return Err("An extension page is too large.".into());
        }
        let mut html = fs::read_to_string(&path)?;
        // Keep the DOCTYPE first so adding a script doesn't select quirks mode.
        let start = html.trim_start_matches('\u{feff}').trim_start();
        let mut at = html.len() - start.len();
        if start
            .get(..9)
            .is_some_and(|s| s.eq_ignore_ascii_case("<!doctype"))
        {
            at += start.find('>').ok_or("Invalid extension page.")? + 1;
        }
        html.insert_str(at, r#"<script src="/tuff-compat.js"></script>"#);
        super::write(&path, html.as_bytes())?;
    }
    Ok(())
}

// Preserve required and optional access separately. In particular, conversion
// does not grant scripting, activeTab or any host the extension didn't request.
fn permissions(m: &mut Value, names: &str, sites: &str) -> Result<()> {
    let mut named = Vec::new();
    let mut hosts = strings(&m[sites]).map(str::to_owned).collect::<Vec<_>>();
    for name in strings(&m[names]) {
        if name == "<all_urls>" || name.contains("://") {
            hosts.push(name.to_owned());
            continue;
        }
        let mapped = match name {
            "menus" => "contextMenus",
            "activeTab"
            | "alarms"
            | "clipboardWrite"
            | "contextMenus"
            | "declarativeContent"
            | "declarativeNetRequest"
            | "declarativeNetRequestWithHostAccess"
            | "declarativeNetRequestFeedback"
            | "idle"
            | "notifications"
            | "scripting"
            | "sidePanel"
            | "storage"
            | "tabs"
            | "unlimitedStorage"
            | "webNavigation" => name,
            _ => {
                return Err(format!(
                    "WebView2 can’t convert the “{name}” permission for this extension."
                )
                .into());
            }
        };
        if !named.contains(&mapped) {
            named.push(mapped);
        }
    }
    if m.get(names).is_some() {
        m[names] = json!(named);
    }
    if !hosts.is_empty() {
        m[sites] = json!(hosts);
    }
    Ok(())
}

fn actions(m: &mut Value) -> Result<()> {
    let fields = m.as_object_mut().ok_or("Missing manifest.")?;
    for old in ["browser_action", "page_action"] {
        if let Some(action) = fields.remove(old) {
            if fields.contains_key("action") || !action.is_object() {
                return Err("This extension needs more than one toolbar action.".into());
            }
            fields.insert("action".into(), action);
        }
    }
    let picture = |v: &Value| {
        v.as_str()
            .is_some_and(|s| !s.to_ascii_lowercase().ends_with(".svg"))
    };
    if let Some(action) = fields.get_mut("action").and_then(Value::as_object_mut) {
        for field in [
            "browser_style",
            "default_area",
            "theme_icons",
            "pinned",
            "show_matches",
            "hide_matches",
        ] {
            action.remove(field);
        }
        if let Some(icon) = action.get("default_icon")
            && !picture(icon)
            && !icon
                .as_object()
                .is_some_and(|sizes| sizes.values().all(picture))
        {
            action.remove("default_icon");
        }
    }
    if let Some(icons) = fields.get_mut("icons").and_then(Value::as_object_mut) {
        icons.retain(|size, icon| size.parse::<u32>().is_ok() && picture(icon));
        if icons.is_empty() {
            fields.remove("icons");
        }
    }
    if let Some(sidebar) = fields.remove("sidebar_action") {
        let panel = sidebar["default_panel"]
            .as_str()
            .ok_or("The add-on is missing its sidebar page.")?;
        fields.insert("side_panel".into(), json!({"default_path":panel}));
    }
    if let Some(options) = fields.get_mut("options_ui").and_then(Value::as_object_mut) {
        options.remove("browser_style");
        options.remove("chrome_style");
    }
    if let Some(commands) = fields.get_mut("commands").and_then(Value::as_object_mut) {
        for old in ["_execute_browser_action", "_execute_page_action"] {
            if let Some(command) = commands.remove(old) {
                commands.entry("_execute_action").or_insert(command);
            }
        }
        commands.remove("_execute_sidebar_action");
    }
    Ok(())
}

fn security_policy(m: &mut Value) -> Result<()> {
    let Some(policy) = m.get_mut("content_security_policy") else {
        return Ok(());
    };
    if policy.is_string() {
        *policy = json!({"extension_pages":policy});
    }
    // Keep the extension's own restrictions. WebView2 enforces the MV3
    // minimum too, so a policy requiring remote scripts or eval can't be used.
    let text = policy["extension_pages"]
        .as_str()
        .ok_or("Unsupported extension security policy.")?;
    for directive in text.split(';') {
        let mut words = directive.split_ascii_whitespace();
        let name = words.next().unwrap_or_default().to_ascii_lowercase();
        if matches!(
            name.as_str(),
            "script-src" | "script-src-elem" | "worker-src" | "object-src"
        ) && words.any(|w| !matches!(w, "'self'" | "'none'" | "'wasm-unsafe-eval'"))
        {
            return Err(
                "This extension requires a script policy unsupported by Manifest V3.".into(),
            );
        }
    }
    Ok(())
}

pub(super) fn convert(folder: &Path, m: &mut Value) -> Result<()> {
    if m["manifest_version"] != 2 && m["manifest_version"] != 3 {
        return Err("Only Manifest V2 and V3 extensions can be converted.".into());
    }
    for feature in [
        "theme",
        "experiment_apis",
        "user_scripts",
        "protocol_handlers",
        "devtools_page",
        "chrome_settings_overrides",
        "chrome_url_overrides",
        "oauth2",
        "externally_connectable",
        "sandbox",
        "content_capabilities",
        "tuff",
    ] {
        if m.get(feature).is_some() {
            return Err(format!(
                "This extension uses “{feature}”, which Tuff can’t convert for WebView2."
            )
            .into());
        }
    }
    permissions(m, "permissions", "host_permissions")?;
    permissions(m, "optional_permissions", "optional_host_permissions")?;
    security_policy(m)?;
    actions(m)?;
    let fields = m.as_object_mut().ok_or("Missing manifest.")?;
    for key in [
        "applications",
        "browser_specific_settings",
        "developer",
        "l10n_resources",
    ] {
        fields.remove(key);
    }
    if let Some(bg) = fields.get_mut("background") {
        background(folder, bg)?;
    }
    if let Some(resources) = fields.get_mut("web_accessible_resources") {
        let list = resources
            .as_array()
            .ok_or("Invalid web-accessible resources.")?;
        if list.iter().any(Value::is_string) {
            if !list.iter().all(Value::is_string) {
                return Err(
                    "This extension mixes incompatible web-accessible resource formats.".into(),
                );
            }
            // In V2 each listed resource was public to every site.
            *resources = json!([{"resources":list,"matches":["<all_urls>"]}]);
        }
    }
    if let Some(scripts) = fields
        .get_mut("content_scripts")
        .and_then(Value::as_array_mut)
    {
        for script in scripts {
            if let Some(files) = script.get("js") {
                let files = files.as_array().ok_or("Invalid content scripts.")?;
                for file in files {
                    resource(folder, file.as_str().ok_or("Invalid script path.")?)?;
                }
                if script["world"].is_null() || script["world"] == "ISOLATED" {
                    script["js"]
                        .as_array_mut()
                        .unwrap()
                        .insert(0, json!(COMPAT));
                }
            }
        }
    }
    create(folder, COMPAT, include_str!("compat.js"))?;
    pages(folder, m)?;
    m["manifest_version"] = json!(3);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::extensions::{Catalog, Review, Source, updates};
    use std::{io::Cursor, time::Instant};

    fn fixture(version: &str) -> (Value, Vec<u8>) {
        let mut archive = zip::ZipWriter::new(Cursor::new(Vec::new()));
        archive
            .start_file("manifest.json", zip::write::SimpleFileOptions::default())
            .unwrap();
        serde_json::to_writer(&mut archive, &json!({
            "manifest_version":2, "name":"Example", "version":version, "permissions":["storage"],
            "browser_specific_settings":{"gecko":{"id":"example@example.org"}}
        })).unwrap();
        let bytes = archive.finish().unwrap().into_inner();
        let about = json!({
            "slug":"example","guid":"example@example.org", "type":"extension",
            "status":"public","is_disabled":false,
            "current_version":{"version": version, "file":{
                "status":"public", "url":"https://addons.mozilla.org/firefox/downloads/file/123/example.xpi",
                "hash":format!("sha256:{:x}", Sha256::digest(&bytes))
            }}
        });
        (about, bytes)
    }

    #[test]
    fn reject_untrusted_metadata_and_check_hash_before_extraction() {
        let (about, mut bytes) = fixture("1");
        let addon = || Addon::new("example".into());
        for (pointer, value) in [
            ("/type", "statictheme"),
            ("/slug", "other"),
            ("/status", "disabled"),
            ("/current_version/file/hash", "sha256:bad"),
            (
                "/current_version/file/url",
                "http://addons.mozilla.org/firefox/downloads/file/123/example.xpi",
            ),
            (
                "/current_version/file/url",
                "https://example.org/firefox/downloads/file/123/example.xpi",
            ),
        ] {
            let mut bad = about.clone();
            *bad.pointer_mut(pointer).unwrap() = json!(value);
            assert!(addon().listing(&bad).is_err(), "{bad}");
        }
        for pointer in ["/guid", "/current_version/version"] {
            let dir = tempfile::tempdir().unwrap();
            let mut bad = about.clone();
            *bad.pointer_mut(pointer).unwrap() = json!("2");
            let listing = addon().listing(&bad).unwrap();
            assert!(addon().unpack(dir.path(), listing, &bytes).is_err());
        }
        let dir = tempfile::tempdir().unwrap();
        bytes.push(1);
        assert!(
            addon()
                .unpack(dir.path(), addon().listing(&about).unwrap(), &bytes)
                .is_err()
        );
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[test]
    fn firefox_reinstall_reuses_only_the_same_addons_key_and_limits() {
        let data = tempfile::tempdir().unwrap();
        let mut catalog = Catalog::load(data.path());
        let prepare = |catalog: &Catalog, version| {
            let Source::Firefox(addon) =
                Source::from_link("https://addons.mozilla.org/firefox/addon/example/", catalog)
                    .unwrap()
            else {
                panic!()
            };
            let (about, bytes) = fixture(version);
            let listing = addon.listing(&about).unwrap();
            let stage = tempfile::tempdir_in(&catalog.root).unwrap();
            let entry = addon.unpack(stage.path(), listing, &bytes).unwrap();
            Review {
                entry,
                stage,
                token: "review".into(),
                created: Instant::now(),
            }
        };
        let review = prepare(&catalog, "1");
        let id = catalog.install(review).unwrap();
        catalog
            .set(&id, "deniedPermissions", &json!(["storage"]))
            .unwrap();
        let mut catalog = Catalog::load(data.path());
        let old = catalog.find(&id).unwrap();
        let update = prepare(&catalog, "2");
        assert!(updates::eligible(old, &update.entry));
        let mut changed = update.entry.clone();
        changed.manifest["permissions"] = json!(["tabs"]);
        assert!(!updates::eligible(old, &changed));
        let mut other = fixture("2").0;
        other["guid"] = json!("other@example.org");
        assert!(Addon::installed(old).unwrap().listing(&other).is_err());
        let mut different = prepare(&catalog, "2");
        different.entry.record["storeGuid"] = other["guid"].clone();
        assert!(!updates::eligible(old, &different.entry));
        assert!(catalog.install(different).is_err());
        assert_eq!(catalog.install(update).unwrap(), id);
        assert_eq!(
            catalog.find(&id).unwrap().limited()["permissions"],
            json!([])
        );
    }
}
