//! Downloads page and WebView2 download coordinator. The host calls configure
//! when preferences change and tick on the UI thread. It supplies the trusted
//! isPrivate and profile fields, presents confirmation cards, then dispatches
//! background jobs on a worker and the other commands through answer.
//!
//! Use the WebView2 profile name for profile. Check confirmation and
//! offer_confirmation before dispatch, passing a confirmed rename as name.
//! After dispatch take_folder reports changes to downloads.folderPath. Each
//! tick, take_started reports the most recent panel request and take_offer
//! provides downloaded .torrent paths for the same opt-in flow as a file open.
//! Forward the torrent core's events with event, and call forget_private when
//! the last Incognito window closes.
use crate::core::Core;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use url::Url;
use uuid::Uuid;

mod platform;
#[cfg(test)]
mod tests;
mod torrents;
mod transfer;
#[cfg(windows)]
mod web;

use transfer::{Job, Limiter, Request, Transfer};

type Reply = Result<Value, String>;
pub type Background = Box<dyn FnOnce() -> Result<Value, String> + Send>;

fn text(v: &Value) -> &str {
    v.as_str().unwrap_or_default()
}
fn private(body: &Value) -> bool {
    body["isPrivate"] == true
}

fn load<T: serde::de::DeserializeOwned + Default>(path: &Path) -> T {
    if let Ok(bytes) = fs::read(path) {
        if let Ok(data) = serde_json::from_slice(&bytes) {
            return data;
        }
        let _ = fs::rename(
            path,
            path.with_extension(format!("unreadable-{}.json", Uuid::new_v4())),
        );
    }
    T::default()
}

fn save(path: &Path, value: &impl Serialize) {
    let write = || -> std::io::Result<()> {
        let parent = path.parent().unwrap();
        fs::create_dir_all(parent)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        file.write_all(&serde_json::to_vec(value)?)?;
        file.persist(path)?;
        Ok(())
    };
    if let Err(e) = write() {
        eprintln!("Couldn’t save {}: {e}", path.display());
    }
}

#[derive(Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct Http {
    turbo: bool,
    connections: usize,
    max_active: usize,
    speed_limit: u64,
    open_torrents: bool,
    advanced: bool,
}

impl Default for Http {
    fn default() -> Self {
        Self {
            turbo: true,
            connections: 8,
            max_active: 5,
            speed_limit: 0,
            open_torrents: true,
            advanced: false,
        }
    }
}

#[derive(Serialize, Deserialize, Copy, Clone, Debug, PartialEq, Eq)]
enum State {
    Running,
    Paused,
    Finished,
    Failed,
    Queued,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Item {
    id: String,
    url: String,
    path: PathBuf,
    state: State,
    reason: Option<String>,
    received: i64,
    total: i64,
    started: String,
    finished: Option<String>,
    profile: Option<String>,
    transfer: Option<Transfer>,
    #[serde(skip)]
    private: bool,
    #[serde(skip)]
    job: Option<Job>,
    #[serde(skip)]
    speed: f64,
    #[serde(skip)]
    sample: Option<(Instant, i64)>,
    #[serde(skip)]
    connections: usize,
    #[cfg(windows)]
    #[serde(skip)]
    native: Option<web::Native>,
}

fn timestamp(s: &str) -> i64 {
    DateTime::parse_from_rfc3339(s)
        .map(|v| v.timestamp_millis())
        .unwrap_or(0)
}

impl Item {
    fn new(url: &str, path: PathBuf, private: bool, profile: Option<String>) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            url: url.into(),
            path,
            state: State::Queued,
            reason: None,
            received: 0,
            total: 0,
            started: Utc::now().to_rfc3339(),
            finished: None,
            profile,
            transfer: None,
            private,
            job: None,
            speed: 0.,
            sample: None,
            connections: 0,
            #[cfg(windows)]
            native: None,
        }
    }

    fn running(&mut self) {
        self.state = State::Running;
        self.reason = None;
        self.sample = Some((Instant::now(), self.received));
    }

    fn update_speed(&mut self, now: Instant) {
        if self.state != State::Running {
            self.speed = 0.;
            self.sample = None;
            return;
        }
        if let Some((at, bytes)) = self.sample {
            let elapsed = now.duration_since(at).as_secs_f64();
            if elapsed < 1. {
                return;
            }
            let speed = (self.received - bytes).max(0) as f64 / elapsed;
            self.speed = if self.speed == 0. {
                speed
            } else {
                self.speed * 0.6 + speed * 0.4
            };
        }
        self.sample = Some((now, self.received));
    }

    fn describe(&self, detail: bool) -> Value {
        let name = self.path.file_name().unwrap_or_default().to_string_lossy();
        let running = self.state == State::Running;
        let speed = if running { self.speed } else { 0. };
        let mut d = json!({
            "id":self.id, "kind":"http","name":name, "state":format!("{:?}",self.state).to_ascii_lowercase(),
            "progress":if self.state==State::Finished {1.} else if self.total > 0 {self.received as f64 / self.total as f64} else {0.},
            "done":self.received, "size":self.total, "speed":speed,
            "connections":if running && self.transfer.is_none() {1} else {self.connections},
            "url":if detail || is_web(&self.url) {self.url.as_str()} else {""},
            "path":self.path,"added":timestamp(&self.started),"category":category(&self.path),
            "resumable":self.transfer.is_some() || self.state == State::Paused || self.state == State::Failed && is_web(&self.url),
            "turbo":self.transfer.is_some()
        });
        if let Some(reason) = &self.reason {
            d["reason"] = json!(reason);
        }
        if let Some(end) = &self.finished {
            d["completed"] = json!(timestamp(end));
        }
        if speed > 0. && self.total > 0 {
            d["eta"] = json!((self.total - self.received).max(0) as f64 / speed);
        }
        if detail {
            d["engine"] = json!("WebView2");
            d["segments"] = json!([]);
            if let Some(t) = &self.transfer {
                d["engine"] = json!("Multi-connection");
                d["ranges"] = json!(t.accepts_ranges);
                if let Some(tag) = &t.tag {
                    d["etag"] = json!(tag);
                }
                if let Some(date) = &t.last_modified {
                    d["modified"] = json!(date);
                }
                d["segments"] = Value::Array(
                    t.segments
                        .iter()
                        .map(|s| {
                            json!([s.start, s.pos, if s.end == i64::MAX { -1 } else { s.end }])
                        })
                        .collect(),
                );
            }
            if self.state == State::Finished
                && let Ok(file) = fs::metadata(&self.path)
            {
                d["exists"] = json!(true);
                d["fileSize"] = json!(file.len());
            }
        }
        d
    }

    fn pause(&mut self) {
        if !matches!(self.state, State::Queued | State::Running) {
            return;
        }
        #[cfg(windows)]
        if let Some(native) = &mut self.native {
            if self.job.is_some() {
                native.release(true);
                self.native = None;
            } else if !native.pause() {
                return;
            }
        }
        if let Some(job) = self.job.take() {
            self.update_transfer(job.pause());
            if self.state != State::Running {
                return;
            }
        }
        self.state = State::Paused;
        self.connections = 0;
        self.speed = 0.;
    }

    fn stop(&mut self) {
        #[cfg(windows)]
        if let Some(mut native) = self.native.take() {
            native.cancel();
        }
        if let Some(job) = self.job.take() {
            self.update_transfer(job.pause());
        }
        if let Some(t) = self.transfer.take() {
            t.discard();
        }
        if self.state != State::Finished {
            self.state = State::Failed;
            self.reason = Some("Stopped".into());
        }
        self.connections = 0;
        self.speed = 0.;
    }

    fn resume(&mut self) -> Result<(), String> {
        if !matches!(self.state, State::Paused | State::Failed) {
            return Ok(());
        }
        #[cfg(windows)]
        if let Some(native) = &self.native {
            if native.resume() {
                self.running();
                return Ok(());
            }
            self.native = None;
        }
        if self.transfer.is_none() {
            if !is_web(&self.url) {
                return Err("Start this download from its original page".into());
            }
            self.transfer = Some(Transfer::new(&self.url));
            self.received = 0;
            self.total = 0;
        }
        self.state = State::Queued;
        self.reason = None;
        Ok(())
    }

    fn finish(&mut self) {
        self.state = State::Finished;
        self.reason = None;
        self.transfer = None;
        self.finished = Some(Utc::now().to_rfc3339());
        if let Ok(m) = self.path.metadata() {
            self.received = m.len() as i64;
        }
        self.total = self.received;
    }

    fn update_transfer(&mut self, snapshot: transfer::Snapshot) {
        self.received = snapshot.transfer.received();
        self.total = snapshot.transfer.total.max(0);
        if let Some(dest) = &snapshot.transfer.destination {
            self.path = dest.clone();
        }
        self.connections = snapshot.connections;
        self.transfer = Some(snapshot.transfer);
        if let Some(result) = snapshot.result {
            self.job = None;
            match result {
                Ok(()) => self.finish(),
                Err(e) if e == "Stopped" => self.stop(),
                Err(e) => {
                    self.state = State::Failed;
                    self.reason = Some(e);
                }
            }
        }
    }

    fn poll(&mut self) {
        if let Some(job) = &self.job {
            let Some(snapshot) = job.snapshot() else {
                return;
            };
            #[cfg(windows)]
            if let Some(native) = &mut self.native {
                if !snapshot.waiting {
                    native.release(true);
                    self.native = None;
                } else if (snapshot.result.is_some() || native.expired()) && job.cancel_handoff() {
                    // The server didn't prove the second request is the same file.
                    // Continue the still-deferred browser request in its place.
                    self.job = None;
                    self.transfer = None;
                    self.connections = 0;
                    native.release(false);
                    return;
                }
            }
            self.update_transfer(snapshot);
        }
        #[cfg(windows)]
        if self.job.is_none() && self.native.is_some() {
            self.poll_native();
        }
    }
}

pub struct Downloads {
    data: PathBuf,
    items: Vec<Item>,
    folder: PathBuf,
    changed_folder: Option<String>,
    keep: bool,
    ask: bool,
    open_safe: bool,
    show_panel: bool,
    started: Option<(String, bool)>,
    http: Http,
    agent: ureq::Agent,
    limiter: Arc<Mutex<Limiter>>,
    saved: Instant,
    torrents: torrents::Torrents,
    picked: HashSet<PathBuf>,
    source: Option<PathBuf>,
    offers: Vec<String>,
    #[cfg(windows)]
    web: web::Web,
}

impl Downloads {
    pub fn new(data: &Path, torrents: Core) -> Self {
        let http: Http = load(&data.join("http-downloads.json"));
        let mut items: Vec<Item> = load(&data.join("downloads.json"));
        for item in &mut items {
            if matches!(item.state, State::Running | State::Paused | State::Queued) {
                let (state, reason) = if item.transfer.is_some() {
                    (State::Paused, "Paused when Tuff quit")
                } else {
                    (State::Failed, "Tuff was closed")
                };
                item.state = state;
                item.reason = Some(reason.into());
            }
        }
        // Only the app's settings store may recover or replace settings.json.
        let settings: Value = fs::read(data.join("settings.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        let mut downloads = Self {
            data: data.into(),
            items,
            folder: PathBuf::new(),
            changed_folder: None,
            keep: true,
            ask: false,
            open_safe: false,
            show_panel: true,
            started: None,
            limiter: Arc::new(Mutex::new(Limiter::new(http.speed_limit))),
            http,
            agent: transfer::agent(),
            saved: Instant::now(),
            torrents: torrents::Torrents::new(data, torrents),
            picked: HashSet::new(),
            source: None,
            offers: Vec::new(),
            #[cfg(windows)]
            web: web::Web::default(),
        };
        downloads.configure(&settings);
        downloads
    }

    pub fn configure(&mut self, settings: &Value) {
        let downloads = &settings["downloads"];
        self.ask = downloads["askWhereToSave"] == true;
        self.open_safe = downloads["openSafeFiles"] == true;
        self.show_panel = downloads["showPanelOnStart"] != false;
        let keep = settings["privacy"]["saveHistory"] != false
            && settings["privacy"]["clearHistoryOnQuit"] != true;
        if self.keep && !keep {
            let _ = fs::remove_file(self.data.join("downloads.json"));
        }
        self.keep = keep;
        self.folder = match text(&downloads["folderPath"]).trim() {
            "" => default_folder(),
            chosen => PathBuf::from(chosen),
        };
        self.torrents.configure(&self.folder);
    }

    pub fn take_folder(&mut self) -> Option<String> {
        self.changed_folder.take()
    }
    pub fn take_offer(&mut self) -> Option<String> {
        self.offers.pop()
    }
    pub fn take_started(&mut self) -> Option<(String, bool)> {
        self.started.take()
    }
    pub fn running(&self, private: bool) -> usize {
        self.items
            .iter()
            .filter(|i| i.private == private && i.state == State::Running)
            .count()
    }

    fn insert(&mut self, item: Item) {
        if self.show_panel {
            let name = item
                .path
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into_owned();
            self.started = Some((name, item.private));
        }
        self.items.insert(0, item);
    }

    fn save(&mut self) {
        if !self.keep {
            return;
        }
        // The history limit must not strand older partial files on disk.
        let list: Vec<_> = self
            .items
            .iter()
            .filter(|i| !i.private)
            .enumerate()
            .filter(|(index, item)| {
                *index < 500
                    || item.transfer.is_some()
                    || matches!(item.state, State::Running | State::Paused | State::Queued)
            })
            .map(|(_, item)| item)
            .collect();
        save(&self.data.join("downloads.json"), &list);
        self.saved = Instant::now();
    }

    pub fn forget_private(&mut self) {
        if self.started.as_ref().is_some_and(|(_, private)| *private) {
            self.started = None;
        }
        self.items.retain_mut(|i| {
            if i.private {
                i.stop();
            }
            !i.private
        });
        #[cfg(windows)]
        self.web.forget_private();
        self.run_queue();
    }

    fn active(&self) -> usize {
        self.items.iter().filter(|i| i.job.is_some()).count()
    }

    fn start(&mut self, index: usize, handoff: bool) {
        let item = &mut self.items[index];
        let Some(mut transfer) = item.transfer.clone() else {
            return;
        };
        transfer.private = item.private;
        let connections = if self.http.turbo {
            self.http.connections
        } else {
            1
        };
        item.job = Some(Job::start(
            transfer,
            connections,
            self.limiter.clone(),
            self.agent.clone(),
            cfg!(windows) && item.profile.is_some(),
            handoff,
        ));
        item.running();
    }

    fn run_queue(&mut self) {
        let mut slots = self
            .http
            .max_active
            .clamp(1, 50)
            .saturating_sub(self.active());
        for i in (0..self.items.len()).rev() {
            if slots == 0 {
                break;
            }
            if self.items[i].state == State::Queued {
                self.start(i, false);
                slots -= 1;
            }
        }
    }

    fn free(&self, name: &str, except: Option<usize>) -> PathBuf {
        let path = self.folder.join(name);
        let stem = path.file_stem().unwrap_or_default().to_string_lossy();
        let suffix = path
            .extension()
            .map(|ext| format!(".{}", ext.to_string_lossy()))
            .unwrap_or_default();
        for n in 0.. {
            let next = if n == 0 {
                path.clone()
            } else {
                path.with_file_name(format!("{stem} ({n}){suffix}"))
            };
            if !next.exists()
                && !self.items.iter().enumerate().any(|(j, item)| {
                    Some(j) != except
                        && (item.transfer.is_some()
                            || matches!(item.state, State::Running | State::Paused | State::Queued))
                        && item
                            .path
                            .to_string_lossy()
                            .eq_ignore_ascii_case(&next.to_string_lossy())
                })
            {
                return next;
            }
        }
        unreachable!()
    }

    fn choose(&self, name: &str, except: Option<usize>) -> Option<PathBuf> {
        let path = self.free(name, except);
        if self.ask {
            platform::save_file(&path)
        } else {
            Some(path)
        }
    }

    fn requests(&mut self, index: usize) {
        while let Some(request) = self.items[index]
            .job
            .as_ref()
            .and_then(|j| j.requests.try_recv().ok())
        {
            match request {
                Request::Choose(name, mime, reply) => {
                    let name = platform::with_extension(name, &mime);
                    let path = self.choose(&name, Some(index));
                    if let Some(path) = &path {
                        self.items[index].path = path.clone();
                    }
                    let _ = reply.send(path.map(|p| {
                        let overwrite = self.ask && p.is_file();
                        (p, overwrite)
                    }));
                }
                Request::Cookies(url, reply) => {
                    #[cfg(windows)]
                    self.web.cookies(&self.items[index], &url, reply);
                    #[cfg(not(windows))]
                    let _ = (url, reply.send(String::new()));
                }
            }
        }
    }

    pub fn tick(&mut self) {
        #[cfg(windows)]
        self.accept_pending();
        let now = Instant::now();
        let mut changed = false;
        for index in 0..self.items.len() {
            let item = &self.items[index];
            if !matches!(item.state, State::Running | State::Paused) {
                continue;
            }
            let before = item.state;
            self.requests(index);
            let item = &mut self.items[index];
            item.poll();
            item.update_speed(now);
            if item.state == before {
                continue;
            }
            changed = true;
            if item.state == State::Finished {
                if self.http.open_torrents && !item.private && extension(&item.path) == "torrent" {
                    self.offers.push(item.path.to_string_lossy().into_owned());
                }
                if self.open_safe && safe(&item.path) {
                    let _ = platform::open(&item.path);
                }
            }
        }
        if changed {
            self.run_queue();
        }
        if changed
            || self.saved.elapsed() >= Duration::from_secs(5)
                && self
                    .items
                    .iter()
                    .any(|i| !i.private && i.state == State::Running)
        {
            self.save();
        }
    }

    fn add(&mut self, url: &str, body: &Value) {
        let profile = body["profile"].as_str().map(String::from);
        let mut item = Item::new(url, self.free(&url_name(url), None), private(body), profile);
        let mut transfer = Transfer::new(url);
        #[cfg(windows)]
        self.web.user_agent(&item, &mut transfer);
        if let Some(referer) = transfer::referrer(text(&body["referrer"]), url) {
            transfer.headers.insert("Referer".into(), referer);
        }
        item.transfer = Some(transfer);
        self.insert(item);
        self.run_queue();
    }

    fn index(&self, body: &Value) -> Option<usize> {
        self.items.iter().position(|i| {
            i.private == private(body) && i.id.eq_ignore_ascii_case(text(&body["id"]))
        })
    }

    fn http_action(&mut self, body: &Value) -> Reply {
        let Some(index) = self.index(body) else {
            return Ok(json!(false));
        };
        let item = &mut self.items[index];
        match text(&body["action"]) {
            "pause" => item.pause(),
            "resume" | "retry" => item.resume()?,
            "stop" => item.stop(),
            "remove" | "removeFile" => {
                if body["action"] == "removeFile" && item.state == State::Finished {
                    platform::recycle(&item.path)?;
                }
                item.stop();
                self.items.remove(index);
            }
            "again" => {
                let url = item.url.clone();
                if !is_web(&url) {
                    return Err("Start this download from its original page".into());
                }
                self.add(&url, body);
            }
            "open" if item.state == State::Finished => platform::open(&item.path)?,
            "reveal" => platform::reveal(&item.path)?,
            "copy" => platform::copy(&item.url)?,
            _ => return Err("Unknown action".into()),
        }
        self.run_queue();
        self.save();
        Ok(json!(true))
    }

    fn set_http(&mut self, key: &str, value: &Value) {
        let number = |low, high| {
            value
                .as_f64()
                .unwrap_or_default()
                .clamp(low as f64, high as f64) as usize
        };
        match key {
            "turbo" => self.http.turbo = value == true,
            "connections" => self.http.connections = number(1, 32),
            "maxActive" => self.http.max_active = number(1, 50),
            "speedLimit" => {
                self.http.speed_limit = number(0, i32::MAX) as u64;
                *self.limiter.lock().unwrap() = Limiter::new(self.http.speed_limit);
            }
            "openTorrents" => self.http.open_torrents = value == true,
            "advanced" => self.http.advanced = value == true,
            _ => return,
        }
        save(&self.data.join("http-downloads.json"), &self.http);
        self.run_queue();
    }

    fn state(&self, body: &Value) -> Value {
        let private = private(body);
        let list: Vec<_> = self.items.iter().filter(|i| i.private == private).collect();
        let mut state = json!({
            "http":list.iter().map(|i| i.describe(false)).collect::<Vec<_>>(),
            "httpSpeed":list.iter().filter(|i| i.state == State::Running).map(|i| i.speed).sum::<f64>(),
            "private":private,"torrentsEnabled":!private && self.torrents.enabled(),"advanced":self.http.advanced,
            "torrents":[],"events":[],"pending":[],"global":{}
        });
        if let Some(detail) = list
            .iter()
            .find(|i| i.id.eq_ignore_ascii_case(text(&body["detail"])))
        {
            state["detail"] = detail.describe(true);
        }
        state
    }

    pub fn confirmation(body: &Value) -> Option<Value> {
        match (text(&body["cmd"]), text(&body["action"])) {
            ("dl.http", "removeFile") => Some(json!({"title":"Move this file to the Recycle Bin?",
                "message":"The file goes to the Recycle Bin and leaves the downloads list.","confirm":"Move to Recycle Bin","destructive":true})),
            ("dl.torrent", "removeWithFiles") => Some(
                json!({"title":"Remove the selected torrents and their files?",
                "message":"The downloaded files go to the Recycle Bin.","confirm":"Remove and Recycle","destructive":true}),
            ),
            ("dl.torrent", "rename") => Some(
                json!({"title":"Rename","message":"The name on disk changes too.",
                "confirm":"Rename","field":"Name","initial":text(&body["current"])}),
            ),
            _ => None,
        }
    }

    /// Prepare on the UI thread. When this returns Some, run the closure once
    /// on a worker and send its result directly to the page. Only call answer
    /// when it returns None, since preparation may have started transfers.
    pub fn background(&mut self, body: &Value) -> Option<Background> {
        if body["cmd"] == "dl.http" && body["action"] == "checksum" {
            let i = self.index(body)?;
            let item = &self.items[i];
            if item.state != State::Finished {
                return Some(Box::new(|| Err("Not downloaded yet".into())));
            }
            let path = item.path.clone();
            let kind = text(&body["hash"]).to_owned();
            return Some(Box::new(move || {
                platform::checksum(&path, &kind).map(Value::String)
            }));
        }
        self.torrent_background(body)
    }

    pub fn answer(&mut self, body: &Value) -> Reply {
        if let Some(work) = self.background(body) {
            return work();
        }
        let private = private(body);
        match text(&body["cmd"]) {
            "dl.state" => Ok(self.state(body)),
            "dl.http" => self.http_action(body),
            "dl.clear" => {
                self.items.retain_mut(|item| {
                    if item.private != private
                        || !matches!(item.state, State::Finished | State::Failed)
                    {
                        return true;
                    }
                    item.stop();
                    false
                });
                self.save();
                Ok(json!(true))
            }
            "dl.setting" if body["scope"] == "http" => {
                self.set_http(text(&body["key"]), &body["value"]);
                Ok(json!(true))
            }
            _ => self.torrent_answer(body),
        }
    }
}

impl Drop for Downloads {
    fn drop(&mut self) {
        for item in &mut self.items {
            if item.private || !self.keep {
                item.stop();
            } else if item.job.is_some() {
                item.pause();
            }
        }
        self.save();
    }
}

// The selected drive may be disconnected or the folder may not exist yet.
// Create it when saving, and report any failure at the requested location.
fn prepare_folder(path: &Path) -> std::io::Result<()> {
    create_folder(
        path.parent()
            .ok_or_else(|| std::io::Error::other("Missing download folder"))?,
    )
}

fn create_folder(folder: &Path) -> std::io::Result<()> {
    use std::io::{Error, ErrorKind};
    if !folder.is_absolute() {
        return Err(Error::other(
            "Choose a download folder with a full path in Settings.",
        ));
    }
    fs::create_dir_all(folder).map_err(|error| {
        let path = folder.display();
        let reason = match error.kind() {
            ErrorKind::AlreadyExists | ErrorKind::NotADirectory =>
                format!("A file blocks the download folder “{path}”. Choose another folder in Settings."),
            ErrorKind::PermissionDenied =>
                format!("Tuff can’t write to the download folder “{path}”. Check its permissions or choose another folder in Settings."),
            ErrorKind::NotFound =>
                format!("The download folder “{path}” is unavailable. Reconnect the drive or choose another folder in Settings."),
            _ => format!("Tuff couldn’t create the download folder “{path}”. {error}"),
        };
        Error::new(error.kind(), reason)
    })
}

fn default_folder() -> PathBuf {
    std::env::var_os("USERPROFILE")
        .or_else(|| std::env::var_os("HOME"))
        .map(PathBuf::from)
        .unwrap_or_default()
        .join("Downloads")
}

fn is_web(s: &str) -> bool {
    Url::parse(s).is_ok_and(|u| matches!(u.scheme(), "http" | "https"))
}

fn decode(s: &str) -> String {
    // Form decoding treats literal '+' as a space, unlike path segments.
    let encoded = format!("x={}", s.replace('+', "%2B").replace('&', "%26"));
    url::form_urlencoded::parse(encoded.as_bytes())
        .next()
        .unwrap()
        .1
        .into_owned()
}

fn url_name(url: &str) -> String {
    let Ok(url) = Url::parse(url) else {
        return "Download".into();
    };
    let last = url
        .path_segments()
        .and_then(|mut s| s.next_back())
        .filter(|s| !s.is_empty());
    clean_name(&decode(last.or(url.host_str()).unwrap_or_default()))
}

fn clean_name(name: &str) -> String {
    let name = name.replace(|c: char| c < ' ' || "<>:\"/\\|?*".contains(c), "_");
    let mut name = name
        .trim()
        .trim_start_matches('.')
        .trim_end_matches(['.', ' '])
        .to_owned();
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    if matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || (stem.starts_with("COM") || stem.starts_with("LPT"))
        && stem.chars().count() == 4
        && stem.ends_with(|c: char| "0123456789¹²³".contains(c))
    {
        name.insert(0, '_');
    }
    if name.encode_utf16().count() > 200 {
        let suffix = name
            .rfind('.')
            .map(|i| &name[i..])
            .filter(|s| s.len() <= 20)
            .unwrap_or_default();
        let mut end = 0;
        for c in name.chars() {
            if end + c.len_utf8() + suffix.len() > 200 {
                break;
            }
            end += c.len_utf8();
        }
        name = format!("{}{suffix}", &name[..end]);
    }
    if name.is_empty() {
        "Download".into()
    } else {
        name
    }
}

fn extension(path: &Path) -> String {
    path.extension()
        .unwrap_or_default()
        .to_string_lossy()
        .to_ascii_lowercase()
}

fn category(path: &Path) -> &'static str {
    match extension(path).as_str() {
        "mp4" | "mkv" | "webm" | "mov" | "avi" => "video",
        "mp3" | "flac" | "wav" | "m4a" | "ogg" => "audio",
        "jpg" | "jpeg" | "png" | "gif" | "webp" | "svg" | "heic" => "image",
        "pdf" | "doc" | "docx" | "txt" | "xlsx" | "pptx" | "csv" | "md" => "document",
        "zip" | "7z" | "rar" | "gz" | "tar" => "archive",
        "exe" | "msi" | "msix" | "iso" => "app",
        _ => "other",
    }
}

fn safe(path: &Path) -> bool {
    matches!(
        extension(path).as_str(),
        "pdf"
            | "png"
            | "jpg"
            | "jpeg"
            | "gif"
            | "heic"
            | "webp"
            | "tiff"
            | "txt"
            | "rtf"
            | "csv"
            | "md"
            | "mp3"
            | "m4a"
            | "wav"
            | "aac"
            | "mp4"
            | "mov"
            | "m4v"
    )
}
