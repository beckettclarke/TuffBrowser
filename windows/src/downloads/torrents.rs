//! The Swift process owns torrent data and the session. Tuff keeps the user's
//! opt-in and the settings that must be supplied again after a core restart.
use super::*;

const PRIVATE: &str = "Torrents aren’t available in Incognito";

#[derive(Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct Choices {
    enabled: bool,
    choice_made: bool,
    settings: serde_json::Map<String, Value>,
}

pub(super) struct Torrents {
    core: Core,
    file: PathBuf,
    folder: PathBuf,
    choices: Choices,
    started: bool,
}

impl Torrents {
    pub fn new(data: &Path, core: Core) -> Self {
        let file = data.join("torrents.json");
        Self {
            core,
            choices: load(&file),
            file,
            folder: PathBuf::new(),
            started: false,
        }
    }

    pub fn enabled(&self) -> bool {
        self.choices.enabled
    }

    fn start(&mut self) {
        if self.started {
            return;
        }
        self.started = true;
        self.core.tell("torrents.start",json!({"folder":self.folder, "enabled":self.enabled(), "settings":self.choices.settings}));
    }

    pub fn configure(&mut self, folder: &Path) {
        if self.folder != folder {
            self.folder = folder.into();
            if self.started {
                self.core.tell("torrents.folder", json!({"path":folder}));
            }
        }
        if self.enabled() {
            self.start();
        }
    }

    fn enable(&mut self, on: bool) {
        self.choices.enabled = on;
        self.choices.choice_made |= on;
        save(&self.file, &self.choices);
        if self.started {
            self.core.tell("torrents.enable", json!({"on":on}));
        } else if on {
            self.start();
        }
    }

    fn use_other(&self, magnet: bool) -> bool {
        !self.enabled() && self.choices.choice_made && platform::other(magnet).is_some()
    }

    fn offers(&mut self, mut list: Vec<Value>, count: usize) -> Background {
        // The same choice applies to a pasted magnet, an opened torrent and
        // a torrent file that has just finished downloading.
        let mut external = Vec::new();
        list.retain(|offer| {
            let link = offer["magnet"].as_str();
            if let Some(value) = link.or(offer["file"].as_str())
                && self.use_other(link.is_some())
            {
                external.push(value.to_string());
                return false;
            }
            true
        });
        if !list.is_empty() && !self.enabled() {
            self.enable(true);
        }
        let core = self.core.clone();
        Box::new(move || {
            for value in external {
                platform::hand_over(&value)?;
            }
            for offer in list {
                core.ask("torrents.offer", offer)?;
            }
            Ok(json!(count))
        })
    }
}

fn magnet(line: &str) -> Option<String> {
    if line
        .get(..7)
        .is_some_and(|s| s.eq_ignore_ascii_case("magnet:"))
    {
        Some(line.to_owned())
    } else if line.len() == 40 && line.bytes().all(|c| c.is_ascii_hexdigit()) {
        Some(format!("magnet:?xt=urn:btih:{line}"))
    } else {
        None
    }
}

fn local_torrent(line: &str) -> Option<PathBuf> {
    let file = Url::parse(line)
        .ok()
        .and_then(|url| url.to_file_path().ok())
        .unwrap_or_else(|| PathBuf::from(line));
    if extension(&file) != "torrent" || !file.is_file() {
        return None;
    }
    std::path::absolute(file).ok()
}

impl Downloads {
    pub fn event(&mut self, name: &str, data: &Value) {
        match name {
            "stopped" if self.torrents.started => {
                self.torrents.started = false;
                self.torrents.start();
            }
            "torrents.settings" => {
                if let Some(settings) = data["settings"].as_object() {
                    self.torrents.choices.settings = settings.clone();
                    save(&self.torrents.file, &self.torrents.choices);
                }
            }
            "torrents.trash" => {
                let path = platform::from_core(text(&data["path"]));
                if path.is_absolute() {
                    std::thread::spawn(move || {
                        if let Err(e) = platform::recycle(&path) {
                            eprintln!("{e}");
                        }
                    });
                }
            }
            "woke" if self.torrents.started => self.torrents.core.tell("torrents.woke", json!({})),
            _ => {}
        }
    }

    pub fn is_torrent_url(address: &str) -> bool {
        if address
            .get(..7)
            .is_some_and(|s| s.eq_ignore_ascii_case("magnet:"))
        {
            return true;
        }
        address
            .get(..8)
            .is_some_and(|s| s.eq_ignore_ascii_case("file:///"))
            && Url::parse(address)
                .ok()
                .and_then(|url| url.to_file_path().ok())
                .is_some_and(|file| extension(&file) == "torrent")
    }

    pub fn offer_confirmation(&self, body: &Value) -> Option<Value> {
        if private(body) || self.torrents.enabled() {
            return None;
        }
        let offers = body["cmd"] == "dl.openTorrent" && !self.torrents.use_other(false)
            || body["cmd"] == "dl.add"
                && text(&body["text"]).lines().map(str::trim).any(|s| {
                    if magnet(s).is_some() {
                        !self.torrents.use_other(true)
                    } else {
                        !is_web(s) && local_torrent(s).is_some() && !self.torrents.use_other(false)
                    }
                });
        offers.then(|| json!({"title":"Download torrents in Tuff?",
            "message":"Tuff can download magnet links and torrent files on its downloads page. You can turn this off there at any time.",
            "confirm":"Use Tuff","destructive":false}))
    }

    /// Only for a trusted file-open event or a magnet link, after the first-use card.
    pub fn offer(&mut self, value: &str, private: bool) -> Result<bool, String> {
        let params = if let Some(link) = magnet(value) {
            json!({"magnet":link})
        } else if let Some(file) = local_torrent(value) {
            json!({"file":file})
        } else {
            return Ok(false);
        };
        if private {
            return Err(PRIVATE.into());
        }
        let external = self.torrents.use_other(params["magnet"].is_string());
        self.torrents.offers(vec![params], 1)()?;
        Ok(!external)
    }

    fn add_lines(&mut self, body: &Value) -> Background {
        let mut count = 0;
        let mut offers = Vec::new();
        let mut denied = false;
        for line in text(&body["text"])
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if let Some(link) = magnet(line) {
                if private(body) {
                    denied = true;
                    continue;
                }
                offers.push(json!({"magnet":link}));
            } else if let Ok(url) = Url::parse(line)
                && matches!(url.scheme(), "http" | "https")
            {
                if !private(body)
                    && self.http.open_torrents
                    && self.torrents.enabled()
                    && url.path().to_ascii_lowercase().ends_with(".torrent")
                {
                    offers.push(json!({"url":line}));
                } else {
                    self.add(line, body);
                }
            } else {
                continue;
            }
            count += 1;
        }
        if count == 0 {
            return Box::new(move || {
                Err(if denied {
                    PRIVATE
                } else {
                    "That isn’t a web address or magnet link"
                }
                .into())
            });
        }
        self.save();
        self.torrents.offers(offers, count)
    }

    pub(super) fn torrent_background(&mut self, body: &Value) -> Option<Background> {
        let cmd = text(&body["cmd"]);
        let private = private(body);
        let core = self.torrents.core.clone();
        let folder = self.folder.clone();
        match cmd {
            "dl.state" if !private && self.torrents.started => {
                let mut state = self.state(body);
                let params = json!({"folder":folder,"detail":body["detail"],"files":body["files"]});
                Some(Box::new(move || {
                    if let Ok(snap) = core.ask("torrents.state", params) {
                        merge_state(&mut state, snap);
                    }
                    Ok(state)
                }))
            }
            "dl.settings" => {
                let http = json!(self.http);
                let enabled = !private && self.torrents.enabled();
                Some(Box::new(move || {
                    let torrent = if enabled {
                        core.ask("torrents.settings", json!({}))?
                    } else {
                        json!({})
                    };
                    Ok(json!({"http":http,"torrent":torrent,"folder":folder}))
                }))
            }
            "dl.pauseAll" | "dl.resumeAll" => {
                let pause = cmd == "dl.pauseAll";
                for i in self.items.iter_mut().filter(|i| i.private == private) {
                    if pause {
                        i.pause();
                    } else if i.state == State::Paused {
                        let _ = i.resume();
                    }
                }
                self.run_queue();
                self.save();
                let active = !private && self.torrents.started;
                Some(Box::new(move || {
                    if active {
                        let all = core.ask("torrents.state", json!({"folder":folder}))?;
                        let ids: Vec<_> = all["torrents"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|t| pause || t["state"] == "paused")
                            .filter_map(|t| t["id"].as_str())
                            .collect();
                        if !ids.is_empty() {
                            core.ask(
                                "torrents.act",
                                json!({"ids":ids,"action":if pause {"pause"} else {"resume"}}),
                            )?;
                        }
                    }
                    Ok(json!(true))
                }))
            }
            "dl.add" => Some(self.add_lines(body)),
            "dl.torrent" | "dl.pending" | "dl.create" | "dl.openTorrent" if private => {
                Some(Box::new(|| Err(PRIVATE.into())))
            }
            "dl.openTorrent" => {
                let files = platform::open_torrents();
                let count = files.len();
                Some(self.torrents.offers(
                    files.into_iter().map(|file| json!({"file":file})).collect(),
                    count,
                ))
            }
            "dl.create" => {
                let Some(source) = self.source.clone().filter(|source| {
                    text(&body["path"]).is_empty() || source == Path::new(text(&body["path"]))
                }) else {
                    return Some(Box::new(|| {
                        Err("Choose a file or folder with the picker first".into())
                    }));
                };
                let name = source.file_name().unwrap_or_default().to_string_lossy();
                let Some(to) = platform::save_file(&folder.join(format!("{name}.torrent"))) else {
                    return Some(Box::new(|| Ok(json!(false))));
                };
                self.torrents.start();
                let mut params = body.clone();
                params["path"] = json!(source);
                params["to"] = json!(to);
                params["seed"] = json!(self.torrents.enabled() && body["seed"] != false);
                Some(Box::new(move || core.ask("torrents.create", params)))
            }
            "dl.pending" => {
                let path = match text(&body["path"]) {
                    "" => folder.clone(),
                    chosen => PathBuf::from(chosen),
                };
                if body["add"] == true && path != folder && !self.picked.contains(&path) {
                    return Some(Box::new(|| {
                        Err("Choose a folder with the folder picker".into())
                    }));
                }
                self.torrents.start();
                let mut params = body.clone();
                Some(Box::new(move || {
                    if params["add"] == true {
                        create_folder(&path).map_err(|e| e.to_string())?;
                        params["path"] = json!(path);
                    }
                    core.ask("torrents.answer", params)
                }))
            }
            "dl.torrent" => {
                self.torrents.start();
                let body = body.clone();
                Some(Box::new(move || torrent_action(&core, &folder, &body)))
            }
            "dl.setting" if !private && body["scope"] != "http" && body["key"] != "folder" => {
                let key = text(&body["key"]);
                let path = text(&body["value"]);
                if key == "ipFilterPath"
                    && !path.is_empty()
                    && !self.picked.contains(Path::new(path))
                {
                    return Some(Box::new(|| {
                        Err("Choose a filter file with the file picker".into())
                    }));
                }
                self.torrents.start();
                let params = json!({"values":{(key):body["value"]}});
                Some(Box::new(move || core.ask("torrents.set", params)))
            }
            _ => None,
        }
    }

    pub(super) fn torrent_answer(&mut self, body: &Value) -> Reply {
        let cmd = text(&body["cmd"]);
        match cmd {
            "dl.chooseFolder" | "dl.chooseFile" | "dl.chooseSource" => {
                let selected = if cmd == "dl.chooseFile" {
                    platform::pick_file()
                } else {
                    platform::folder()
                };
                if let Some(path) = &selected {
                    self.picked.insert(path.clone());
                    if cmd != "dl.chooseFolder" {
                        self.source = Some(path.clone());
                    }
                }
                Ok(json!(selected))
            }
            "dl.setting" if body["key"] == "folder" => {
                let path = PathBuf::from(text(&body["value"]));
                if !self.picked.contains(&path) || !path.is_dir() {
                    return Err("Choose a folder with the folder picker".into());
                }
                self.folder = path;
                self.changed_folder = Some(self.folder.to_string_lossy().into_owned());
                self.torrents.configure(&self.folder);
                Ok(json!(true))
            }
            "dl.torrents" | "dl.setting" if private(body) => Err(PRIVATE.into()),
            "dl.torrents" => {
                self.torrents.enable(body["enabled"] == true);
                Ok(json!(self.torrents.enabled()))
            }
            _ => Err("Unknown command".into()),
        }
    }
}

fn merge_state(state: &mut Value, mut snapshot: Value) {
    for key in ["torrents", "global", "events", "pending", "detail"] {
        if key == "detail" && !state[key].is_null() {
            continue;
        }
        if !snapshot[key].is_null() {
            state[key] = snapshot[key].take();
        }
    }
    fn normalize(item: &mut Value) {
        for key in ["path", "savePath"] {
            if let Some(s) = item[key].as_str() {
                item[key] = json!(platform::from_core(s));
            }
        }
    }
    if let Some(list) = state["torrents"].as_array_mut() {
        for item in list {
            normalize(item);
        }
    }
    if state["detail"]["kind"] != "http" && state["detail"].is_object() {
        normalize(&mut state["detail"]);
    }
}

fn torrent_action(core: &Core, folder: &Path, body: &Value) -> Reply {
    let action = text(&body["action"]);
    let id = text(&body["id"]);
    let ask = |method: &str, mut params: Value| {
        params["id"] = json!(id);
        core.ask(&format!("torrents.{method}"), params)
    };
    let params = match action {
        "open" | "openFile" | "reveal" | "revealFile" => {
            // The only path used here comes from the engine, never from the page.
            let value = ask("path", json!({"file":body["file"]}))?;
            let path = platform::from_core(text(&value));
            if !path.is_absolute() {
                return Err("File not found".into());
            }
            if action.starts_with("open") && path.exists() {
                platform::open(&path)?;
            } else {
                platform::reveal(&path)?;
            }
            return Ok(json!(true));
        }
        "copyMagnet" | "export" => {
            let state = core.ask("torrents.state", json!({"folder":folder,"detail":id}))?;
            if action == "copyMagnet" {
                platform::copy(text(&state["detail"]["magnet"]))?;
                return Ok(json!(true));
            }
            let name = clean_name(text(&state["detail"]["name"]));
            let Some(to) = platform::save_file(&folder.join(format!("{name}.torrent"))) else {
                return Ok(json!(false));
            };
            json!({"path":to})
        }
        "move" => {
            let Some(path) = platform::folder() else {
                return Ok(json!(false));
            };
            json!({"path":path})
        }
        "rename" => {
            let name = text(&body["name"]).trim();
            if name.is_empty() {
                return Ok(json!(false));
            }
            if clean_name(name) != name {
                return Err("Choose a valid Windows file name".into());
            }
            json!({"name":name,"file":body["file"]})
        }
        "limits" => json!({"down":body["down"],"up":body["up"]}),
        "files" => json!({"changes":body["changes"]}),
        "stream" => json!({"file":body["file"]}),
        "addTrackers" => json!({"text":body["text"]}),
        "removeTracker" => json!({"url":body["url"]}),
        "addPeer" => json!({"addr":body["addr"]}),
        _ => {
            let ids = body["ids"]
                .as_array()
                .cloned()
                .unwrap_or_else(|| vec![json!(id)]);
            return ask(
                "act",
                json!({"ids":ids,"action":action,"value":body["value"]}),
            );
        }
    };
    ask(action, params)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_snapshot_preserves_http_details_and_normalizes_core_paths() {
        let mut state = json!({"http":[],"detail":{"kind":"http","name":"manual.pdf"}});
        let snapshot = json!({"torrents":[{"path":"/C:/downloads/file.txt"}],
            "events":[],"global":{"down":1000},"pending":[{"token":"one"}],
            "detail":{"savePath":"C:/downloads","magnet":"magnet:?xt=urn:btih:abc"}});
        merge_state(&mut state, snapshot.clone());
        assert_eq!(state["torrents"][0]["path"], r"C:\downloads\file.txt");
        assert_eq!(state["detail"]["name"], "manual.pdf");
        assert_eq!(state["pending"][0]["token"], "one");
        state["detail"] = Value::Null;
        merge_state(&mut state, snapshot);
        assert_eq!(state["detail"]["savePath"], r"C:\downloads");
    }
}
