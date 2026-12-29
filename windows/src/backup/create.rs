use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};

fn plural(n: usize, noun: &str) -> String {
    format!("{n} {noun}{}", if n == 1 { "" } else { "s" })
}

pub(super) fn backup(
    data: &Path,
    ask: &Ask,
    p: &Value,
    target: &Path,
    items: &[&str],
    password: Option<&str>,
) -> Result<()> {
    if password == Some("") {
        return Err("Type a password.".into());
    }
    let has = |item| items.contains(&item);
    let prepared = ask("backup.prepare", json!({"keys":has("passwords")}))?;
    if !prepared.is_object() {
        return Err("Tuff couldn’t save your data. Try restarting Tuff.".into());
    }
    let mut session = snapshot(data, p)?;
    let profiles = profiles::list(&session["profiles"])?;
    let mut pack = archive::Pack::new();
    let mut summaries = json!({});
    for item in items {
        for name in shared_files(item) {
            if name.ends_with(".key") {
                continue;
            }
            let path = data.join(name);
            if path.try_exists()? {
                if !path.is_file() {
                    return Err(format!("Couldn’t read {name}.").into());
                }
                pack.copy(&format!("files/{name}"), &path)?;
            }
        }
        for name in windows_files(item) {
            let source = data.join(name);
            if source.try_exists()? {
                if (*name == "Torrents") != source.is_dir() {
                    return Err(format!("Couldn’t read {name}.").into());
                }
                pack.copy(&format!("windows/{name}"), &source)?;
            }
        }
    }
    if has("extensions") {
        for folder in extension_dirs(data)? {
            pack.copy(&format!("windows/{folder}"), &data.join(&folder))?;
        }
        summaries["extensions"] = json!(plural(
            array(&optional(&data.join("extensions.json"))?).len(),
            "extension"
        ));
    }
    if has("settings") {
        pack.json("settings.json", &settings(data, p)?)?;
        summaries["settings"] = json!("Settings and theme");
    }
    if has("spaces") {
        session::filter(&mut session, items)?;
        pack.json("files/session.json", &session)?;
        let spaces: Vec<_> = std::iter::once(&session)
            .chain(array(&session["windows"]))
            .flat_map(|w| array(&w["spaces"]))
            .collect();
        summaries["spaces"] = json!(format!(
            "{}, {}",
            plural(spaces.len(), "space"),
            plural(profiles.len(), "profile")
        ));
        if has("tabs") {
            let tabs = spaces
                .iter()
                .flat_map(|s| array(&s["tabs"]))
                .filter(|t| t["url"].is_string())
                .count();
            summaries["tabs"] = json!(plural(tabs, "tab"));
        }
    }
    if has("passwords") {
        // On Windows the on-disk key is protected for this user. Export only
        // the key returned by the running vault, never its protected copy.
        for name in ["passwords", "autofill"] {
            if data.join(format!("{name}.sealed")).try_exists()? {
                let key = prepared[format!("{name}Key")].as_str().and_then(|s| STANDARD.decode(s).ok())
                    .filter(|key| key.len() == 32).ok_or("The key to your passwords couldn’t be read. Turn off Passwords to back up the rest.")?;
                pack.write(&format!("files/{name}.key"), &key)?;
            }
        }
    }
    if has("sites") {
        let sites = optional(&data.join("sites.json"))?;
        sites::write(&mut pack, &sites)?;
        summaries["sites"] = json!(plural(sites.as_object().map_or(0, |o| o.len()), "site"));
    }
    if has("cookies") {
        let sets = profiles::cookies(p["cookies"].clone(), &Value::Null, Some(&profiles))?;
        pack.json("cookies.json", &sets)?;
        let total = array(&sets)
            .iter()
            .map(|s| array(&s["cookies"]).len())
            .sum();
        summaries["cookies"] = json!(plural(total, "cookie"));
    }
    for (key, noun) in [
        ("bookmarks", "bookmark"),
        ("history", "page"),
        ("passwords", "login"),
    ] {
        if has(key) {
            summaries[key] = json!(plural(prepared[key].as_u64().unwrap_or(0) as usize, noun));
        }
    }
    // Keep windowsItems present even when empty. The old app uses its
    // presence to recognize Windows files. A Mac ignores this field entirely.
    let (own, shared): (Vec<_>, Vec<_>) = items
        .iter()
        .copied()
        .partition(|i| WINDOWS_ONLY.contains(i));
    pack.json(
        "manifest.json",
        &json!({
            "format":1, "created":Utc::now().to_rfc3339_opts(SecondsFormat::Secs,true),
            "appVersion":env!("CARGO_PKG_VERSION"), "items":shared, "windowsItems":own,
            "profiles":profiles, "summaries":summaries
        }),
    )?;
    pack.save(target, password)
}

const FOLDER: &str = "Automatic Backups";
const CONFIG: &str = "automatic-backups.json";

pub(super) fn copies(folder: &Path) -> Result<Vec<(i64, PathBuf)>> {
    let mut copies = Vec::new();
    if folder.try_exists()? {
        ensure_directory(folder)?;
        for file in fs::read_dir(folder)? {
            let file = file?;
            let name = file.file_name();
            if let Some((date, id)) = name
                .to_str()
                .and_then(|n| n.strip_prefix("Tuff Auto "))
                .and_then(|n| n.strip_suffix(".tuffbackup"))
                .and_then(|n| n.split_once(' '))
                && let Ok(date) = date.parse::<i64>()
                && DateTime::<Utc>::from_timestamp(date, 0).is_some()
                && Uuid::parse_str(id).is_ok()
                && file.file_type()?.is_file()
            {
                copies.push((date, file.path()));
            }
        }
    }
    copies.sort_unstable_by(|a, b| b.cmp(a));
    Ok(copies)
}

pub(super) fn schedule(data: &Path, ask: &Ask, method: &str, p: &Value) -> Result<Value> {
    let config = data.join(CONFIG);
    let setting = if method == "backup.schedule" {
        p.clone()
    } else {
        optional(&config)?
    };
    let (frequency, days) = match setting["frequency"]
        .as_str()
        .unwrap_or("Off")
        .to_ascii_lowercase()
        .as_str()
    {
        "daily" => ("Daily", 1),
        "weekly" => ("Weekly", 7),
        "off" => ("Off", 0),
        _ => return Err("Choose Daily, Weekly or Off.".into()),
    };
    if method == "backup.schedule" {
        save(&config, &json!({"frequency":frequency}))?;
    }
    if method == "backup.tick" && days == 0 {
        return Ok(Value::Null);
    }
    let folder = data.join(FOLDER);
    let mut copies = copies(&folder)?;
    let now = Utc::now().timestamp();
    if method != "backup.status"
        && days > 0
        && copies
            .first()
            .is_none_or(|(date, _)| now - date >= days * 86400)
    {
        let file = folder.join(format!(
            "Tuff Auto {now} {}.tuffbackup",
            Uuid::new_v4().to_string().to_uppercase()
        ));
        backup(data, ask, p, &file, AUTOMATIC, None)?;
        copies.insert(0, (now, file));
        for (_, path) in copies.iter().skip(7) {
            fs::remove_file(path)?;
        }
    }
    let last = copies
        .first()
        .and_then(|(date, _)| DateTime::<Utc>::from_timestamp(*date, 0));
    Ok(
        json!({"frequency":frequency,"last":last.map(|d|d.to_rfc3339()),"path":copies.first().map(|c|&c.1)}),
    )
}
