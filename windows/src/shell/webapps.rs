//! Installed sites use the same Web Apps/<compact UUID>/app.json and --app
//! command as previous versions. Only IDs select a directory on disk.
use super::*;
#[cfg(windows)]
use std::sync::Mutex;
use std::{collections::HashSet, path::PathBuf};

#[cfg(windows)]
static EDIT: Mutex<()> = Mutex::new(());

fn contains(scope: &str, url: &str) -> bool {
    let (Some(scope), Some(url)) = (website(scope), website(url)) else {
        return false;
    };
    scope.origin() == url.origin() && url.path().starts_with(scope.path())
}

fn folder(data: &Path, id: Uuid) -> PathBuf {
    data.join("Web Apps").join(id.simple().to_string())
}

fn record(data: &Path, id: Uuid) -> Option<Value> {
    let app = read(&folder(data, id).join("app.json"), Value::Null).ok()?;
    if Uuid::parse_str(text(&app["id"])?).ok()? != id
        || !contains(text(&app["scope"])?, text(&app["startUrl"])?)
    {
        return None;
    }
    Some(app)
}

fn installed(data: &Path) -> Vec<Value> {
    let mut all: Vec<_> = fs::read_dir(data.join("Web Apps"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            if !entry.file_type().ok()?.is_dir() {
                return None;
            }
            let name = entry.file_name();
            let name = name.to_str()?;
            if name.len() != 32 {
                return None;
            }
            record(data, Uuid::parse_str(name).ok()?)
        })
        .collect();
    all.sort_by_cached_key(|a| text(&a["name"]).unwrap_or_default().to_lowercase());
    all
}

fn for_url(data: &Path, url: &str) -> Option<Value> {
    installed(data)
        .into_iter()
        .filter(|a| text(&a["scope"]).is_some_and(|scope| contains(scope, url)))
        .max_by_key(|a| text(&a["scope"]).map_or(0, str::len))
}

/// Resolve an untrusted --app argument. An out-of-scope URL must never
/// navigate the installed app's privileged profile, even on a second launch.
pub fn web_app(data: &Path, id: &str, url: Option<&str>) -> Option<Value> {
    let mut app = record(data, Uuid::parse_str(id).ok()?)?;
    let scope = text(&app["scope"])?;
    let launch = url
        .filter(|u| contains(scope, u))
        .or_else(|| text(&app["startUrl"]))?;
    app["url"] = json!(launch);
    Some(app)
}

fn short_title(title: &str) -> Option<&str> {
    for sep in [" | ", " – ", " — ", " - ", " · "] {
        if let Some((_, name)) = title.rsplit_once(sep)
            && name.trim().chars().count() >= 2
        {
            return Some(name.trim());
        }
    }
    (title.chars().count() <= 40).then_some(title)
}

fn color(css: &str) -> Option<String> {
    let css = css.trim().to_ascii_lowercase();
    match css.as_str() {
        "white" => return Some("#FFFFFF".into()),
        "black" => return Some("#000000".into()),
        _ => {}
    }
    if let Some(hex) = css.strip_prefix('#') {
        if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        return match hex.len() {
            3 | 4 => Some(format!(
                "#{}",
                hex.chars()
                    .take(3)
                    .flat_map(|c| [c, c])
                    .collect::<String>()
                    .to_ascii_uppercase()
            )),
            6 | 8 => Some(format!("#{}", hex[..6].to_ascii_uppercase())),
            _ => None,
        };
    }
    let rgb = css
        .strip_prefix("rgb(")
        .or_else(|| css.strip_prefix("rgba("))?
        .strip_suffix(')')?;
    let mut values = rgb
        .split([',', ' ', '/'])
        .filter(|s| !s.is_empty())
        .map(|s| s.parse::<u8>().ok());
    Some(format!(
        "#{:02X}{:02X}{:02X}",
        values.next()??,
        values.next()??,
        values.next()??
    ))
}

fn icon_candidates(base: &Url, raw: &Value, page: &Value) -> Vec<Value> {
    let mut icons = Vec::new();
    for entry in items(&raw["icons"]) {
        let Some(src) = text(&entry["src"]).and_then(|s| base.join(s).ok()) else {
            continue;
        };
        let purposes = text(&entry["purpose"]).unwrap_or("any").to_lowercase();
        if purposes == "monochrome" {
            continue;
        }
        let fills = purposes.split_whitespace().any(|s| s == "maskable");
        let size = if entry["type"] == "image/svg+xml"
            || src.path().to_ascii_lowercase().ends_with(".svg")
        {
            512
        } else {
            text(&entry["sizes"])
                .unwrap_or("")
                .split_whitespace()
                .filter_map(|size| {
                    let (w, h) = size.split_once(['x', 'X'])?;
                    Some(w.parse::<u32>().ok()?.min(h.parse().ok()?))
                })
                .max()
                .unwrap_or(0)
        };
        let order = if size < 180 {
            3
        } else if fills {
            0
        } else {
            1
        };
        icons.push((order, size, src, fills));
    }
    for (key, order) in [("touchIcons", 2), ("icons", 4)] {
        for entry in items(&page[key]) {
            if let Some(src) = text(&entry["url"]).and_then(|s| Url::parse(s).ok()) {
                icons.push((
                    order,
                    entry["size"].as_u64().unwrap_or(0) as u32,
                    src,
                    order == 2,
                ));
            }
        }
    }
    icons.sort_by_key(|(order, size, ..)| (*order, std::cmp::Reverse(*size)));
    let mut seen = HashSet::new();
    icons
        .into_iter()
        .filter_map(|(_, _, src, fills)| {
            if !matches!(src.scheme(), "https" | "http" | "data") || !seen.insert(src.clone()) {
                return None;
            }
            Some(json!({"url":src.as_str(),"fillsTile":fills}))
        })
        .collect()
}

/// Accept page metadata plus WebView2's Page.getAppManifest answer. Empty
/// manifest URLs indicate the synthetic defaults returned for an ordinary page.
fn plan(params: &Value) -> Answer {
    if params["isPrivate"] == true || params["private"] == true || params["incognito"] == true {
        return Err("A private page can’t be installed.".into());
    }
    let mut here = text(&params["url"])
        .and_then(website)
        .filter(|u| u.username().is_empty() && u.password().is_none())
        .ok_or("Only a website can be installed as an app.")?;
    here.set_fragment(None);
    let page = &params["page"];
    let answer = &params["manifest"];
    let base = text(&answer["url"]).and_then(website);
    let manifest = if base.is_some() {
        &answer["manifest"]
    } else {
        &Value::Null
    };
    let raw: Value = base
        .as_ref()
        .and_then(|_| text(&answer["data"]))
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let from_manifest = |field: &str, raw_field: &str| {
        let base = base.as_ref()?;
        let mut url = base
            .join(text(&manifest[field]).or_else(|| text(&raw[raw_field]))?)
            .ok()?;
        if !matches!(url.scheme(), "http" | "https")
            || url.origin() != here.origin()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        url.set_fragment(None);
        Some(url)
    };
    let start = from_manifest("startUrl", "start_url").unwrap_or_else(|| here.clone());
    let mut scope = if base.is_none() {
        here.join("/").map_err(error)?
    } else if let Some(scope) =
        from_manifest("scope", "scope").filter(|u| start.path().starts_with(u.path()))
    {
        scope
    } else {
        start.join(".").map_err(error)?
    };
    scope.set_query(None);
    let host = here.host_str().ok_or("Missing site name")?;
    let name = text(&params["name"])
        .or_else(|| text(&manifest["name"]))
        .or_else(|| text(&raw["name"]))
        .or_else(|| text(&manifest["shortName"]))
        .or_else(|| text(&raw["short_name"]))
        .or_else(|| text(&page["appName"]))
        .or_else(|| {
            text(&page["title"])
                .or_else(|| text(&params["title"]))
                .and_then(short_title)
        })
        .unwrap_or_else(|| host.strip_prefix("www.").unwrap_or(host));
    let name = name
        .chars()
        .filter(|c| !c.is_control())
        .take(60)
        .collect::<String>();
    let theme = text(&raw["theme_color"])
        .and_then(color)
        .or_else(|| text(&page["themeColor"]).and_then(color));
    Ok(
        json!({"name":name,"startUrl":start.as_str(),"scope":scope.as_str(),"themeColor":theme,
        "backgroundColor":text(&raw["background_color"]).and_then(color),
        "icons":icon_candidates(base.as_ref().unwrap_or(&here),&raw,page)}),
    )
}

#[cfg(any(test, windows))]
fn safe_name(name: &str) -> String {
    let name: String = name
        .chars()
        .map(|c| {
            if c.is_control() || "<>:\"/\\|?*".contains(c) {
                '-'
            } else {
                c
            }
        })
        .collect();
    let name = name.trim_matches([' ', '.']);
    if name.is_empty() {
        return "Web App".into();
    }
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    let reserved = matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || ["COM", "LPT"].iter().any(|p| {
        stem.strip_prefix(p).is_some_and(|n| {
            matches!(
                n,
                "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"
            )
        })
    });
    if reserved {
        format!("_{name}")
    } else {
        name.into()
    }
}

#[cfg(any(test, windows))]
fn shortcut_path(root: &Path, app: &Value) -> Option<PathBuf> {
    // Never follow an arbitrary path from a restored app.json.
    let path = PathBuf::from(text(&app["shortcut"])?);
    let stem = path.file_stem()?.to_str()?;
    (path.parent() == Some(root)
        && path.extension()?.eq_ignore_ascii_case("lnk")
        && safe_name(stem) == stem)
        .then_some(path)
}

#[cfg(windows)]
fn owned_shortcut(root: &Path, app: &Value) -> Option<PathBuf> {
    let file = shortcut_path(root, app)?;
    let id = Uuid::parse_str(text(&app["id"])?).ok()?;
    // A user may have renamed another link over the old one. Leave it alone.
    if file.exists() && !native::belongs_to(&file, id).unwrap_or(false) {
        return None;
    }
    Some(file)
}

#[cfg(windows)]
fn shortcuts(data: &Path) -> Result<PathBuf, String> {
    if trial() {
        return Ok(data.join("Start Menu"));
    }
    let programs = native::folder(&windows::Win32::UI::Shell::FOLDERID_Programs).map_err(error)?;
    Ok(programs.join(if cfg!(debug_assertions) {
        "Tuff Apps (Debug)"
    } else {
        "Tuff Apps"
    }))
}

#[cfg(windows)]
fn publish(data: &Path, id: Uuid, mut app: Value, old: Option<&Value>) -> Answer {
    let program = std::env::current_exe().map_err(error)?;
    let root = shortcuts(data)?;
    let dir = folder(data, id);
    fs::create_dir_all(&root).map_err(error)?;
    let previous = old.and_then(|a| owned_shortcut(&root, a));
    let name = safe_name(text(&app["name"]).unwrap_or("Web App"));
    let file = (1..=10000)
        .map(|i| {
            root.join(if i == 1 {
                format!("{name}.lnk")
            } else {
                format!("{name} {i}.lnk")
            })
        })
        .find(|p| previous.as_ref() == Some(p) || !p.exists())
        .ok_or("Too many apps with this name.")?;
    let icon = dir.join("icon.ico");
    let staged = tempfile::Builder::new()
        .suffix(".lnk")
        .tempfile_in(&root)
        .map_err(error)?
        .into_temp_path();
    native::shortcut(
        &staged,
        &program,
        &id.simple().to_string(),
        icon.is_file().then_some(icon.as_path()),
    )
    .map_err(error)?;
    let replacing = previous.as_ref() == Some(&file);
    if replacing {
        staged.persist(&file)
    } else {
        staged.persist_noclobber(&file)
    }
    .map_err(error)?;
    app["program"] = json!(program);
    app["shortcut"] = json!(file);
    if let Err(e) = save(&dir.join("app.json"), &app) {
        if !replacing {
            let _ = fs::remove_file(file);
        }
        return Err(e);
    }
    if let Some(old) = previous.filter(|p| p != &file) {
        let _ = fs::remove_file(old);
    }
    Ok(app)
}

#[cfg(windows)]
fn install(data: &Path, params: &Value) -> Answer {
    let plan = plan(params)?;
    let icon = super::icons::make(params, &plan);
    let _edit = EDIT.lock().map_err(error)?;
    let old = for_url(data, text(&params["url"]).ok_or("Missing URL")?);
    let id = old
        .as_ref()
        .and_then(|a| Uuid::parse_str(text(&a["id"])?).ok())
        .unwrap_or_else(Uuid::new_v4);
    let dir = folder(data, id);
    let mut app = old
        .clone()
        .unwrap_or_else(|| json!({"id":id.to_string().to_ascii_uppercase()}));
    for key in ["name", "scope", "startUrl", "themeColor"] {
        app[key] = plan[key].clone();
    }
    if let Ok(profile) = guid(&params["profileId"]) {
        app["profileId"] = json!(profile);
    }
    if let Some((png, ico)) = icon {
        write(&dir.join("icon.png"), &png)?;
        write(&dir.join("icon.ico"), &ico)?;
    }
    publish(data, id, app, old.as_ref())
}

#[cfg(windows)]
pub(super) fn refresh(data: &Path) {
    let Ok(_edit) = EDIT.lock() else { return };
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    let Ok(root) = shortcuts(data) else { return };
    for app in installed(data) {
        if app["shortcut"].is_null() {
            continue;
        }
        if text(&app["program"]).map(Path::new) == Some(program.as_path())
            && shortcut_path(&root, &app).is_some()
        {
            continue;
        }
        if let Some(id) = text(&app["id"]).and_then(|s| Uuid::parse_str(s).ok()) {
            let _ = publish(data, id, app.clone(), Some(&app));
        }
    }
}

/// During Velopack uninstall remove this copy's links only. Never delete
/// unrelated files users may have placed in the same Start menu folder.
#[cfg(windows)]
pub(super) fn remove_shortcuts() {
    let Ok(local) = native::folder(&windows::Win32::UI::Shell::FOLDERID_LocalAppData) else {
        return;
    };
    let data = local
        .join(if cfg!(debug_assertions) {
            "Tuff (Debug)"
        } else {
            "Tuff"
        })
        .join("Data");
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    let Ok(root) = shortcuts(&data) else { return };
    for app in installed(&data) {
        if text(&app["program"]).map(Path::new) == Some(program.as_path())
            && let Some(path) = owned_shortcut(&root, &app)
        {
            let _ = fs::remove_file(path);
        }
    }
    let _ = fs::remove_dir(root);
}

pub(super) fn service(data: &Path, method: &str, params: &Value) -> Answer {
    match method {
        "webApps.list" => Ok(Value::Array(installed(data))),
        "webApps.for" => {
            Ok(for_url(data, text(&params["url"]).ok_or("Missing URL")?).unwrap_or_default())
        }
        "webApps.get" => web_app(
            data,
            text(&params["id"]).ok_or("Missing app ID")?,
            text(&params["url"]),
        )
        .ok_or_else(|| "App not found".into()),
        "webApps.plan" => plan(params),
        #[cfg(windows)]
        "webApps.install" if !cfg!(test) => install(data, params),
        #[cfg(windows)]
        "webApps.open" | "webApps.reveal" | "webApps.uninstall" | "webApps.window"
            if !cfg!(test) =>
        {
            let _edit = EDIT.lock().map_err(error)?;
            let id =
                Uuid::parse_str(text(&params["id"]).ok_or("Missing app ID")?).map_err(error)?;
            let mut app = record(data, id).ok_or("App not found")?;
            let root = shortcuts(data)?;
            let shortcut = owned_shortcut(&root, &app);
            match method {
                "webApps.open" => {
                    // The main instance already handles --app, including reuse.
                    std::process::Command::new(std::env::current_exe().map_err(error)?)
                        .arg("--app")
                        .arg(id.simple().to_string())
                        .spawn()
                        .map_err(error)?;
                }
                "webApps.reveal" => native::reveal(&shortcut.ok_or("Shortcut not found")?)?,
                "webApps.window" => {
                    app["window"] = params["window"].clone();
                    save(&folder(data, id).join("app.json"), &app)?;
                }
                _ => {
                    if let Some(path) = shortcut
                        && path.exists()
                    {
                        fs::remove_file(path).map_err(error)?;
                    }
                    fs::remove_dir_all(folder(data, id)).map_err(error)?;
                    let _ = fs::remove_dir(root);
                    // Only the WebView host can close views and delete their profile.
                    return Ok(json!({"id":app["id"],"deleteProfile":app["id"]}));
                }
            }
            Ok(Value::Null)
        }
        _ => Err("Web app shortcuts require Windows.".into()),
    }
}

/// Run when the user chooses Install Page as App. ExecuteScript returns an
/// object suitable for the page field of webApps.plan and webApps.install.
pub const APP_INFO_SCRIPT: &str = r#"(() => {
    const meta = k => document.querySelector('meta[name="'+k+'"]')?.content || '';
    const links = [...document.querySelectorAll('link[rel][href]')];
    const pictures = names => links.filter(l => names.some(n => l.rel.toLowerCase().split(/\s+/).includes(n)))
      .slice(0,32).map(l => ({url:l.href, size:Math.max(0,...[...l.sizes].slice(0,32).map(s => {
        const m = /^(\d+)x(\d+)$/i.exec(s); return m ? Math.min(+m[1],+m[2]) : 0;
      }))}));
    return {title:document.title,appName:meta('application-name')||meta('apple-mobile-web-app-title'),
      themeColor:meta('theme-color'),icons:pictures(['icon']),
      touchIcons:pictures(['apple-touch-icon','apple-touch-icon-precomposed'])};
})()"#;

pub fn web_app_keeps(app: &Value, url: &str) -> bool {
    website(url).is_none() || text(&app["scope"]).is_some_and(|scope| contains(scope, url))
}

/// Inject only in the installed app's view. Handle leave and badge only from
/// its main frame, separately from the trusted settings service channel.
pub fn web_app_script(app: &Value) -> String {
    let Some(scope) = text(&app["scope"]).and_then(website) else {
        return String::new();
    };
    r#"if (window === top) (() => {
      const scope = new URL(SCOPE), post = window.chrome?.webview?.postMessage?.bind(window.chrome.webview);
      if (!post || location.origin !== scope.origin || !location.pathname.startsWith(scope.pathname)) return;
      addEventListener('click', e => {
        if (!e.isTrusted || e.defaultPrevented || e.button) return;
        const link = e.composedPath().find(n => n.tagName === 'A' && n.href);
        if (!link || link.hasAttribute('download')) return;
        let to;
        try { to = new URL(link.href); } catch { return; }
        if (!/^https?:$/.test(to.protocol) || (to.origin === scope.origin && to.pathname.startsWith(scope.pathname))) return;
        e.preventDefault();
        post({tuff:'leave',url:to.href});
      });
      const define = (name,value) => Object.defineProperty(Navigator.prototype,name,{configurable:true,writable:true,value});
      define('setAppBadge', async function setAppBadge(contents) {
        const n = contents === undefined ? -1 : Number(contents);
        if (contents !== undefined && !(Number.isFinite(n) && n >= 0)) throw new TypeError('Invalid app badge count.');
        post({tuff:'badge',value:Math.min(Math.floor(n),2147483647)});
      });
      define('clearAppBadge', async function clearAppBadge() {post({tuff:'badge',value:0});});
    })();"#.replace("SCOPE",&json!(scope.as_str()).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn manifest_scope_and_icon_priority() {
        let plan = plan(&json!({"url":"https://app.example.com/mail/inbox#x","page":{"touchIcons":[{"url":"https://app.example.com/touch.png","size":180}]},
            "manifest":{"url":"https://app.example.com/static/app.webmanifest",
                "data":r##"{"name":" Mail ","theme_color":"#abc","icons":[{"src":"small.png","sizes":"48x48"},{"src":"big.png","sizes":"192x192 512x512"},{"src":"/mask.png","sizes":"512x512","purpose":"maskable"},{"src":"mono.png","sizes":"512x512","purpose":"monochrome"}]}"##,
                "manifest":{"startUrl":"https://app.example.com/mail/?a#b","scope":"https://app.example.com/mail/"}}})).unwrap();
        assert_eq!(plan["name"], "Mail");
        assert_eq!(plan["themeColor"], "#AABBCC");
        assert_eq!(plan["startUrl"], "https://app.example.com/mail/?a");
        assert_eq!(plan["scope"], "https://app.example.com/mail/");
        assert_eq!(plan["icons"].as_array().unwrap().len(), 4);
        assert_eq!(plan["icons"][0]["url"], "https://app.example.com/mask.png");
        assert_eq!(
            plan["icons"][1]["url"],
            "https://app.example.com/static/big.png"
        );
        assert_eq!(plan["icons"][2]["fillsTile"], true);
    }

    #[test]
    fn page_defaults_and_untrusted_manifest() {
        let mut request =
            json!({"url":"https://www.example.com/a/b?c#d","title":"Inbox (3) - Example Mail"});
        let plain = plan(&request).unwrap();
        assert_eq!(plain["name"], "Example Mail");
        assert_eq!(plain["scope"], "https://www.example.com/");
        request["manifest"] = json!({"url":"https://www.example.com/app.json","manifest":{"startUrl":"https://other.org/","scope":"https://www.example.com/elsewhere/"}});
        let saved = plan(&request).unwrap();
        assert_eq!(saved["startUrl"], "https://www.example.com/a/b?c");
        assert_eq!(saved["scope"], "https://www.example.com/a/");
        assert!(plan(&json!({"url":"file:///unsafe"})).is_err());
        assert!(plan(&json!({"url":"https://example.org","isPrivate":true})).is_err());
    }

    #[test]
    fn app_launch_stays_in_scope_and_profile_directory() {
        let dir = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        let start = "https://a.com/mail/home";
        save(
            &folder(dir.path(), id).join("app.json"),
            &json!({"id":id.to_string(),"scope":"https://a.com/mail/","startUrl":start}),
        )
        .unwrap();
        let launch =
            |url| web_app(dir.path(), &id.simple().to_string(), Some(url)).unwrap()["url"].clone();
        assert_eq!(
            launch("https://a.com:443/mail/box"),
            "https://a.com:443/mail/box"
        );
        for bad in [
            "http://a.com/mail/",
            "https://a.com/mail/../x",
            "https://a.com:444/mail/",
            "about:blank",
        ] {
            assert_eq!(launch(bad), start);
        }
        assert!(web_app(dir.path(), "../../other", None).is_none());
        assert_eq!(safe_name(" .. "), "Web App");
        assert_eq!(safe_name("con.txt"), "_con.txt");
        assert_eq!(safe_name("a:b?c"), "a-b-c");
        assert!(
            shortcut_path(
                dir.path(),
                &json!({"shortcut":dir.path().join("../outside.lnk")})
            )
            .is_none()
        );
    }
}
