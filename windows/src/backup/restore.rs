use super::*;

const PENDING: &str = "PendingRestore";
const BEFORE: &str = "Before Restore";
const PLAN: &str = "plan.json";
const MOVES: &str = "kept-profiles.json";
const EXTRAS: [&str; 2] = ["cookies", "extensions"];

pub(super) fn open(data: &Path, ask: &Ask, p: &Value, path: &Path, restore: bool) -> Result<Value> {
    let mut info = named(path);
    let Some(temp) = archive::open(path, p["password"].as_str())? else {
        info["locked"] = json!(true);
        return Ok(info);
    };
    let root = temp.path();
    let manifest = read(&root.join("manifest.json")).map_err(|_| INVALID)?;
    let format = manifest["format"].as_u64().ok_or(INVALID)?;
    if format > 1 {
        return Err(NEWER.into());
    }
    if format != 1
        || !manifest["items"].is_array()
        || ["windowsItems", "files"]
            .iter()
            .any(|key| !manifest[key].is_null() && !manifest[key].is_array())
    {
        return Err(INVALID.into());
    }
    let windows = manifest["windowsItems"].is_array();
    let profiles = profiles::list(&manifest["profiles"])?;
    let holds: Vec<_> = ALL
        .iter()
        .copied()
        .filter(|item| {
            (windows || *item != "downloads")
                && array(&manifest["items"])
                    .iter()
                    .chain(array(&manifest["windowsItems"]))
                    .any(|id| id.as_str().is_some_and(|s| s.eq_ignore_ascii_case(item)))
        })
        .collect();
    if !restore {
        info["items"] = json!(holds);
        info["profiles"] = json!(profiles);
        for key in ["created", "appVersion"] {
            info[key] = manifest[key].clone();
        }
        info["summaries"] = manifest["summaries"]
            .as_object()
            .cloned()
            .unwrap_or_default()
            .into();
        return Ok(info);
    }
    let items = selected(p, &holds)?;
    if !items.iter().all(|i| holds.contains(i)) {
        return Err(INCOMPLETE.into());
    }
    // Mac-only inputs that get converted rather than copied must be
    // accounted for too, before a partial conversion can replace live data.
    if !windows {
        for name in array(&manifest["files"]).iter().filter_map(Value::as_str) {
            let source = match name {
                "site-permissions.json" | "site-zoom.json" | "site-settings.json"
                    if items.contains(&"sites") =>
                {
                    root.join("files").join(name)
                }
                "external-app-links.json" if items.contains(&"sites") => root.join(name),
                "extensions.json" if items.contains(&"extensions") => root.join("files").join(name),
                _ => continue,
            };
            if !source.is_file() {
                return Err(INCOMPLETE.into());
            }
        }
    }
    let local = profiles::list(&snapshot(data, p)?["profiles"])?;
    let mapping = profiles::mapping(&profiles, &local, &items, &p["map"]);
    if let Some(mapping) = &mapping {
        if array(&mapping["destinations"]).is_empty() {
            return Err("There’s no profile to receive the selected data.".into());
        }
        // A matching name is a suggestion. Let the user confirm it, even
        // when every name has exactly one match.
        if !p["map"].is_object()
            || array(&mapping["sources"]).len() > mapping["map"].as_object().map_or(0, |m| m.len())
        {
            return Ok(json!({"mapping":mapping}));
        }
    }
    if data.join(PENDING).try_exists()? {
        return Err("Finish the previous restore before starting another one.".into());
    }
    // Only publish a complete restore. A failed check must never leave a
    // partial cookie replacement or profile move for the next launch.
    let stage = tempfile::Builder::new()
        .prefix("Restore-")
        .tempdir_in(data)?;
    let pending = stage.path();
    let files = pending.join("files");
    fs::create_dir(&files)?;
    let mut plan = Plan {
        items: items.iter().map(|s| s.to_string()).collect(),
        ..Plan::default()
    };
    let has = |item| items.contains(&item);
    if has("passwords") {
        for name in ["passwords", "autofill"] {
            let sealed = root.join(format!("files/{name}.sealed")).is_file();
            let key = root.join(format!("files/{name}.key")).is_file();
            if sealed != key {
                return Err(INCOMPLETE.into());
            }
            if sealed || windows || manifest["files"].is_array() {
                plan.replace.push(format!("{name}.protected"));
            }
        }
        if ask("backup.check", json!({"folder":root.join("files")}))? != true {
            return Err("The passwords in this backup can’t be opened. Turn off Passwords to restore the rest.".into());
        }
    }
    let mut take = |folder: &str, name: &str| -> Result<()> {
        let source = root.join(folder).join(name);
        if !source.try_exists()? {
            if array(&manifest["files"]).iter().any(|v| v == name) {
                return Err(INCOMPLETE.into());
            }
            // Without an inventory a legacy Mac backup only replaces what
            // it actually carries. Windows wrote a complete snapshot.
            if windows || manifest["files"].is_array() {
                plan.replace.push(name.to_owned());
            }
            return Ok(());
        }
        let dest = files.join(name);
        if name == "Torrents" || name.starts_with("Extensions/") {
            ensure_directory(&source)?;
            fs::create_dir_all(dest.parent().ok_or(INVALID)?)?;
            copy_dir(&source, &dest)?;
        } else {
            if !source.is_file() {
                return Err(INCOMPLETE.into());
            }
            if name.ends_with(".json") {
                check_json(name, &read(&source)?)?;
            }
            fs::copy(source, dest)?;
        }
        plan.include(name);
        Ok(())
    };
    for item in &items {
        for name in shared_files(item) {
            take("files", name)?;
        }
        if windows {
            for name in windows_files(item) {
                take("windows", name)?;
            }
        }
    }
    if has("extensions") {
        if windows {
            let mut folders = extension_dirs(&root.join("windows"))?;
            folders.extend(extension_dirs(data)?);
            for name in folders {
                take("windows", &name)?;
            }
        } else {
            let source = root.join("files/extensions.json");
            if source.try_exists()? {
                let records = read(&source)?;
                check_json("extensions.json", &records)?;
                save(&pending.join("extensions.json"), &records)?;
            }
        }
    }
    if has("settings") {
        let merged = crate::settings::merge(settings(data, p)?, read(&root.join("settings.json"))?)
            .ok_or("The settings in this backup can’t be read.")?;
        save(&files.join("settings.json"), &merged)?;
        plan.include("settings.json");
    }
    if has("spaces") {
        let mut session = read(&root.join("files/session.json"))?;
        session::filter(&mut session, &items)?;
        if !profiles.is_empty() && profiles::list(&session["profiles"])? != profiles {
            return Err(INCOMPLETE.into());
        }
        save(&files.join("session.json"), &session)?;
        plan.include("session.json");
    }
    if has("sites") && !windows {
        save(&files.join("sites.json"), &sites::read_mac(root)?)?;
        plan.include("sites.json");
    }
    if has("cookies") {
        let map = mapping
            .as_ref()
            .filter(|_| !has("spaces"))
            .map_or(&Value::Null, |m| &m["map"]);
        let sets = profiles::cookies(read(&root.join("cookies.json"))?, map, None)?;
        save(&pending.join("cookies.json"), &sets)?;
    }
    if let Some(mapping) = mapping {
        save(
            &pending.join(MOVES),
            &json!({"items":mapping["items"],"map":mapping["map"]}),
        )?;
    }
    plan.validate()?;
    save(&pending.join(PLAN), &plan)?;
    fs::rename(pending, data.join(PENDING))?;
    Ok(json!({"staged":true}))
}

fn copy_dir(from: &Path, to: &Path) -> Result<()> {
    fs::create_dir(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let dest = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &dest)?;
        } else if entry.file_type()?.is_file() {
            fs::copy(entry.path(), dest)?;
        } else {
            return Err(INVALID.into());
        }
    }
    Ok(())
}

fn check_json(name: &str, value: &Value) -> Result<()> {
    fn valid_id(id: &Value) -> bool {
        id.is_null() || id.as_str().is_some_and(|s| Uuid::parse_str(s).is_ok())
    }
    fn bookmarks(list: &Value) -> bool {
        list.as_array().is_some_and(|items| {
            items.iter().all(|item| {
                valid_id(&item["id"])
                    && item["title"].is_string()
                    && (item["url"].is_null() || item["url"].is_string())
                    && (item["children"].is_null() || bookmarks(&item["children"]))
            })
        })
    }
    let valid = match name {
        "bookmarks.json" => value.as_object().is_some_and(|m| {
            m.iter()
                .all(|(id, list)| Uuid::parse_str(id).is_ok() && bookmarks(list))
        }),
        "history.json" => value.as_array().is_some_and(|pages| {
            pages.iter().all(|page| {
                page["url"].is_string()
                    && page["title"].is_string()
                    && page["visits"].is_i64()
                    && page["lastVisit"].is_number()
                    && valid_id(&page["profileID"])
            })
        }),
        "extensions.json" | "downloads.json" | "link-routes.json" | "custom-bangs.json"
        | "site-mods.json" => value
            .as_array()
            .is_some_and(|a| a.iter().all(Value::is_object)),
        "sites.json" => value
            .as_object()
            .is_some_and(|m| m.values().all(Value::is_object)),
        _ => value.is_array() || value.is_object(),
    };
    if !valid {
        return Err(INCOMPLETE.into());
    }
    Ok(())
}

// The legacy Windows app uses this same journal. Only the restart path
// touches live data, and each completed rename is recorded durably.
#[derive(Default, Serialize, Deserialize)]
struct Plan {
    items: Vec<String>,
    replace: Vec<String>,
    present: BTreeSet<String>,
    #[serde(default)]
    started: bool,
    #[serde(default)]
    completed: BTreeSet<String>,
    #[serde(default)]
    original: Option<BTreeSet<String>>,
}

impl Plan {
    fn include(&mut self, name: &str) {
        self.replace.push(name.to_owned());
        self.present.insert(name.to_owned());
    }

    fn validate(&mut self) -> Result<()> {
        // Legacy Windows plans used backslashes in extension directories.
        for path in &mut self.replace {
            *path = path.replace('\\', "/");
        }
        for set in [&mut self.present, &mut self.completed] {
            *set = set.iter().map(|p| p.replace('\\', "/")).collect();
        }
        let mut seen = BTreeSet::new();
        for path in &self.replace {
            let allowed = matches!(
                path.as_str(),
                "session.json" | "settings.json" | "passwords.protected" | "autofill.protected"
            ) || ALL.iter().any(|i| {
                shared_files(i).contains(&path.as_str())
                    || windows_files(i).contains(&path.as_str())
            }) || path
                .strip_prefix("Extensions/")
                .is_some_and(|n| archive::safe_name(n) && user_extension(n));
            if !allowed || !seen.insert(path.to_ascii_lowercase()) {
                return Err(INVALID.into());
            }
        }
        if !self
            .present
            .iter()
            .chain(&self.completed)
            .all(|p| self.replace.contains(p))
        {
            return Err(INVALID.into());
        }
        Ok(())
    }
}

fn move_to(from: &Path, to: &Path) -> Result<()> {
    fs::create_dir_all(to.parent().ok_or(INVALID)?)?;
    fs::rename(from, to)?;
    Ok(())
}

fn remove(path: &Path) -> Result<()> {
    if path.is_dir() {
        fs::remove_dir_all(path)?;
    } else if path.try_exists()? {
        fs::remove_file(path)?;
    }
    Ok(())
}

pub(super) fn apply(data: &Path) -> Result<()> {
    let pending = data.join(PENDING);
    if !pending.try_exists()? {
        return Ok(());
    }
    ensure_directory(&pending)?;
    let journal = pending.join(PLAN);
    if !journal.try_exists()? {
        return cleanup(&pending);
    }
    let parsed = serde_json::from_slice::<Plan>(&fs::read(&journal)?)
        .ok()
        .and_then(|mut plan| plan.validate().ok().map(|_| plan));
    let mut plan = match parsed {
        Some(plan) => plan,
        None => {
            // Leave it available for recovery without retrying a malformed
            // or unsafe journal on every later launch.
            set_aside(data, &pending)?;
            return Err("The restore’s plan can’t be read.".into());
        }
    };
    for base in [data.to_path_buf(), data.join(BEFORE), pending.join("files")] {
        if base.try_exists()? {
            ensure_directory(&base)?;
            if base.join("Extensions").try_exists()? {
                ensure_directory(&base.join("Extensions"))?;
            }
        }
    }
    if let Err(error) = replace(data, &pending, &mut plan) {
        rollback(data, &pending, &plan)
            .map_err(|e| format!("{error} Tuff couldn’t put back the previous files. {e}"))?;
        return Err(error);
    }
    cleanup(&pending)
}

fn replace(data: &Path, pending: &Path, plan: &mut Plan) -> Result<()> {
    let before = data.join(BEFORE);
    let journal = pending.join(PLAN);
    let files = pending.join("files");
    if !plan.started {
        let mut original = BTreeSet::new();
        for name in &plan.replace {
            if plan.present.contains(name) && !files.join(name).try_exists()? {
                return Err(INCOMPLETE.into());
            }
            if data.join(name).try_exists()? {
                original.insert(name.clone());
            }
        }
        remove(&before)?;
        fs::create_dir(&before)?;
        plan.original = Some(original);
        plan.started = true;
        save(&journal, plan)?;
    }
    for name in &plan.replace {
        let current = data.join(name);
        let kept = before.join(name);
        let staged = files.join(name);
        if !plan.completed.contains(name) {
            // If the last rename succeeded but the journal update did not,
            // do not move the replacement into Before Restore on retry.
            if !plan.present.contains(name) || staged.try_exists()? {
                if current.try_exists()? {
                    if kept.try_exists()? {
                        return Err(INCOMPLETE.into());
                    }
                    move_to(&current, &kept)?;
                }
                if plan.present.contains(name) {
                    move_to(&staged, &current)?;
                }
            } else if plan.original.as_ref().is_some_and(|set| set.contains(name))
                && !kept.try_exists()?
            {
                return Err(INCOMPLETE.into());
            }
            plan.completed.insert(name.clone());
            save(&journal, plan)?;
        }
        if plan.present.contains(name) && !current.try_exists()? {
            return Err(INCOMPLETE.into());
        }
    }
    // Swift reads this before sync opens, so missing records don't become
    // deletions on the user's other devices.
    save(&data.join("restored-items.json"), &plan.items)?;
    fs::remove_file(journal)?;
    Ok(())
}

fn rollback(data: &Path, pending: &Path, plan: &Plan) -> Result<()> {
    if plan.started {
        for name in plan.replace.iter().rev() {
            let current = data.join(name);
            let kept = data.join(BEFORE).join(name);
            let staged = pending.join("files").join(name);
            if plan.present.contains(name)
                && !staged.try_exists()?
                && current.try_exists()?
                && (kept.try_exists()?
                    || plan.completed.contains(name)
                    || plan
                        .original
                        .as_ref()
                        .is_some_and(|set| !set.contains(name)))
            {
                move_to(&current, &staged)?;
            }
            if kept.try_exists()? && !current.try_exists()? {
                move_to(&kept, &current)?;
            }
        }
    }
    set_aside(data, pending)
}

fn set_aside(data: &Path, pending: &Path) -> Result<()> {
    fs::rename(
        pending,
        data.join(format!("Cancelled Restore {}", Uuid::new_v4())),
    )?;
    Ok(())
}

fn cleanup(pending: &Path) -> Result<()> {
    for file in [PLAN, MOVES, "cookies.json", "extensions.json"] {
        if pending.join(file).try_exists()? {
            return Ok(());
        }
    }
    remove(pending)
}

pub(super) fn finish(data: &Path, ask: &Ask, method: &str, p: &Value) -> Result<Value> {
    let pending = data.join(PENDING);
    let mut result = json!({});
    if !pending.try_exists()? || pending.join(PLAN).try_exists()? {
        return Ok(result);
    }
    ensure_directory(&pending)?;
    let moves = pending.join(MOVES);
    if method == "backup.finish" && moves.try_exists()? {
        if ask("backup.move", read(&moves)?)? != true {
            return Err("Tuff couldn’t move the restored profiles.".into());
        }
        fs::remove_file(moves)?;
    }
    for name in EXTRAS {
        let file = pending.join(format!("{name}.json"));
        if !file.try_exists()? {
            continue;
        }
        if method == "backup.finish" {
            result[name] = read(&file)?;
        } else if p[name] == true {
            fs::remove_file(file)?;
        }
    }
    cleanup(&pending)?;
    Ok(result)
}
