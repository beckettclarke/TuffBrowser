//! The Windows shell boundary. Only trusted Tuff UI may dispatch service calls here.
//! Incoming links and --app launches have separate, read-only entry points.
use serde_json::{Value, json};
use std::{fs, io::Write, path::Path};
use url::Url;
use uuid::Uuid;

#[cfg(any(windows, test))]
mod crashes;
#[cfg(any(windows, test))]
mod icons;
#[cfg(any(windows, test))]
mod jump;
mod links;
#[cfg(windows)]
mod native;
#[cfg(windows)]
mod registration;
#[cfg(windows)]
mod updates;
#[cfg(any(windows, test))]
mod usage;
#[cfg(windows)]
pub use usage::Usage;
mod webapps;

#[cfg(windows)]
pub use icons::badge;
#[cfg(windows)]
pub use jump::jump_list;
pub use links::destination;
#[cfg(windows)]
pub use native::{identify, sender};
#[cfg(windows)]
pub use updates::quitting;
pub use webapps::{APP_INFO_SCRIPT, web_app, web_app_keeps, web_app_script};

type Answer = Result<Value, String>;

fn error(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn text(v: &Value) -> Option<&str> {
    v.as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn items(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn guid(id: &Value) -> Result<String, String> {
    text(id)
        .and_then(|s| Uuid::parse_str(s).ok())
        .map(|id| id.to_string().to_ascii_uppercase())
        .ok_or_else(|| "Invalid ID".into())
}

fn website(url: &str) -> Option<Url> {
    let url = Url::parse(url).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.has_host()).then_some(url)
}

fn read(path: &Path, absent: Value) -> Answer {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(bytes.strip_prefix(&[239, 187, 191]).unwrap_or(&bytes))
            .map_err(error),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(absent),
        Err(e) => Err(error(e)),
    }
}

fn write(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let dir = path.parent().ok_or("Missing folder")?;
    fs::create_dir_all(dir).map_err(error)?;
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(error)?;
    file.write_all(bytes).map_err(error)?;
    file.persist(path).map_err(error)?;
    Ok(())
}

fn save(path: &Path, value: &Value) -> Result<(), String> {
    write(path, &serde_json::to_vec(value).map_err(error)?)
}

#[cfg(windows)]
fn trial() -> bool {
    cfg!(test) || std::env::var_os("TUFF_DATA_DIR").is_some_and(|dir| !dir.is_empty())
}

/// Run before single-instance forwarding. Velopack's short-lived installer hooks
/// must finish even when another Tuff process owns the main window.
pub fn startup() {
    #[cfg(windows)]
    if !cfg!(test) {
        velopack::VelopackApp::build()
            .set_auto_apply_on_startup(false)
            .on_before_uninstall_fast_callback(|_| {
                if !trial() {
                    registration::forget();
                    webapps::remove_shortcuts();
                }
            })
            .run();
    }
}

/// Start exactly one replacement after the normal close prompts have passed.
/// A pending installer has to relaunch Tuff itself, after replacing the files.
#[cfg(windows)]
pub fn restart(data: &Path, update: bool) -> Result<(), String> {
    if update || updates::service(data, "updates.status", &Value::Null)?["onQuit"] == true {
        updates::service(data, "updates.restart", &Value::Null)?;
        return Ok(());
    }
    let mut next = std::process::Command::new(std::env::current_exe().map_err(error)?);
    next.arg("--after").arg(std::process::id().to_string());
    #[cfg(debug_assertions)]
    {
        next.env(
            "TUFF_DEBUG_SCRIPT",
            std::env::var_os("TUFF_DEBUG_SCRIPT_AFTER").unwrap_or_default(),
        );
        next.env_remove("TUFF_DEBUG_SCRIPT_AFTER");
        if let Some(mut log) = std::env::var_os("TUFF_DEBUG_LOG").filter(|s| !s.is_empty()) {
            log.push(".after");
            next.env("TUFF_DEBUG_LOG", log);
        }
    }
    next.spawn().map(|_| ()).map_err(error)
}

/// Called once after launch. File and COM work stays off the UI thread.
pub fn refresh(data: &Path, settings: &Value) {
    #[cfg(windows)]
    if !cfg!(test) {
        let data = data.to_owned();
        let settings = settings.clone();
        std::thread::spawn(move || {
            if !trial() {
                registration::refresh();
            }
            updates::start(&data);
            webapps::refresh(&data);
            let session = read(&data.join("session.json"), Value::Null).unwrap_or_default();
            jump_list(&settings, &session);
        });
    }
    #[cfg(not(windows))]
    let _ = (data, settings);
}

pub fn service(data: &Path, method: &str, params: &Value) -> Answer {
    match method {
        "links.list" | "links.save" | "links.remove" | "links.move" | "links.match"
        | "links.apps" => links::service(data, method, params),
        "webApps.list" | "webApps.get" | "webApps.for" | "webApps.plan" | "webApps.install"
        | "webApps.open" | "webApps.reveal" | "webApps.uninstall" | "webApps.window" => {
            webapps::service(data, method, params)
        }
        #[cfg(windows)]
        "crashes.list" => crashes::load(),
        #[cfg(windows)]
        "defaultBrowser.status" => Ok(json!(registration::is_default())),
        #[cfg(windows)]
        "defaultBrowser" if !trial() => registration::choose(),
        #[cfg(windows)]
        "defaultBrowser" => Err("A temporary copy can’t register as your default browser.".into()),
        #[cfg(windows)]
        "settings.folder" | "settings.log" if !cfg!(test) => {
            let cache = if trial() {
                data
            } else {
                data.parent().unwrap_or(data)
            }
            .join("Cache");
            let log = cache.join("tuff.log");
            if method == "settings.log" && !log.is_file() {
                return Err("There’s no log for this session yet.".into());
            }
            native::open(if method == "settings.log" { &log } else { data })?;
            Ok(Value::Null)
        }
        #[cfg(windows)]
        "jumpList.update" if !cfg!(test) => {
            jump_list(&params["settings"], &params["session"]);
            Ok(Value::Null)
        }
        #[cfg(windows)]
        name if name.starts_with("updates.") && !cfg!(test) => {
            updates::service(data, method, params)
        }
        _ => Err(format!("Unsupported shell method: {method}")),
    }
}
