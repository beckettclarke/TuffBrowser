//! The UI thread owns all windows and WebView2 objects. Work from COM callbacks
//! and pipe readers enters the same queue after the current event returns.
use crate::{
    backup,
    browser::Browser,
    chrome,
    core::Process,
    downloads::Downloads,
    extensions::Extensions,
    launch, links, pages, settings, shell,
    sites::Sites,
    storage::{self, Storage},
    viewer,
};
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap, VecDeque},
    rc::Rc,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
use web::{Kind, Tag, View};
use webview2_com::Microsoft::Web::WebView2::Win32::*;
use windows::{
    Win32::{
        Foundation::{HWND, RECT},
        System::Com::*,
        UI::WindowsAndMessaging::*,
    },
    core::{HSTRING, Interface},
};

mod commands;
mod menu;
mod native;
mod services;
mod views;
mod web;

type UiJob = Box<dyn FnOnce(&mut App)>;
type Reply = Result<Value, String>;
type Answer = Box<dyn FnOnce(&mut App, bool, Vec<String>)>;
type WorkerReply = Box<dyn FnOnce(&mut App, Reply)>;
thread_local! {static JOBS:RefCell<VecDeque<UiJob>>=RefCell::default();}
fn defer(f: impl FnOnce(&mut App) + 'static) {
    JOBS.with_borrow_mut(|queue| queue.push_back(Box::new(f)))
}
/// Resolve the requesting page on the UI thread when its prompt is shown.
pub(crate) fn ask_page(web: &ICoreWebView2, prompt: Value) -> mpsc::Receiver<(bool, Vec<String>)> {
    let (tx, rx) = mpsc::channel();
    let web = web.clone();
    defer(move |a| {
        if let Some((&k, _)) = a
            .windows
            .iter()
            .find(|(_, w)| w.pages.values().any(|v| v.web == web))
        {
            a.prompt(k, prompt, move |_, ok, fields| {
                let _ = tx.send((ok, fields));
            });
        }
    });
    rx
}
fn text(v: &Value) -> &str {
    v.as_str().unwrap_or_default()
}
fn list(v: &Value) -> &[Value] {
    v.as_array().map(Vec::as_slice).unwrap_or_default()
}
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
fn is_web(url: &str) -> bool {
    url::Url::parse(url).is_ok_and(|u| matches!(u.scheme(), "https" | "http"))
}
fn profile_name(profile: &str) -> String {
    profile.replace('-', "").to_ascii_lowercase()
}

struct Window {
    hwnd: HWND,
    chrome_host: HWND,
    browser: Browser,
    private: bool,
    app: Option<Value>,
    chrome: Option<View>,
    ready: bool,
    dirty: bool,
    pages: HashMap<String, View>,
    pending: HashMap<String, (Tag, Kind, String)>,
    failed: HashMap<String, String>,
    panes: HashMap<String, RECT>,
    initial: Vec<Value>,
    share: Option<native::Share>,
    media_tab: Option<String>,
    context_menu: Option<menu::Menu>,
    prompts: VecDeque<(Value, Answer)>,
    restore: Option<WINDOWPLACEMENT>,
    bookmarks: Vec<Value>,
    bookmark_profile: String,
    paused: bool,
    state: Value,
}

struct App {
    core: Process,
    core_ready: bool,
    usage: shell::Usage,
    speech: menu::Speech,
    torrents: Process,
    settings: Value,
    prefs: Rc<RefCell<Value>>,
    env: ICoreWebView2Environment10,
    sites: Sites,
    tracking: Rc<RefCell<links::Tracking>>,
    downloads: Downloads,
    extensions: Extensions,
    windows: BTreeMap<usize, Window>,
    retired: Vec<View>,
    main: usize,
    active: usize,
    parked: Option<Browser>,
    serial: u64,
    applied: i64,
    last_sync: Value,
    sign_in: Option<(String, String)>,
    exit: bool,
    save_at: Option<Instant>,
    startup_deadline: Option<Instant>,
    last_housekeeping: Instant,
    next_backup: Instant,
    tick_count: u64,
    restoring_cookies: bool,
    restore_extensions: Vec<Value>,
    work: mpsc::Sender<(u64, Reply)>,
    results: mpsc::Receiver<(u64, Reply)>,
    handlers: HashMap<u64, WorkerReply>,
    #[cfg(debug_assertions)]
    debug: crate::debug::DebugScript,
    // Release the single-instance lock after the child processes and views.
    storage: Storage,
}

pub fn run() {
    shell::startup();
    let mut args: Vec<_> = std::env::args().skip(1).collect();
    native::wait_after(&mut args);
    let sender = shell::sender();
    let storage = match Storage::open(&args, sender.clone()) {
        Ok(Some(s)) => s,
        Ok(None) => return,
        Err(e) => {
            eprintln!("Opening data folder: {e}");
            std::process::exit(1)
        }
    };
    let log = storage.cache.join("tuff.log");
    let panic_log = log.clone();
    std::panic::set_hook(Box::new(move |info| {
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&panic_log)
        {
            let _ = writeln!(f, "{info}");
        }
    }));
    let result = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok() }
        .map_err(err)
        .and_then(|_| {
            let result = App::launch(storage, args, sender);
            unsafe {
                CoUninitialize();
            }
            result
        });
    if let Err(e) = result {
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(log)
        {
            let _ = writeln!(f, "Tuff could not start: {e}");
        }
        std::process::exit(1)
    }
}

impl App {
    fn launch(
        mut storage: Storage,
        args: Vec<String>,
        sender: Option<String>,
    ) -> Result<(), String> {
        storage.log(&format!("Tuff {}", env!("TUFF_VERSION")));
        backup::apply_pending(&storage.data)?;
        let (raw, saved) = storage.load().map_err(err)?;
        let settings = settings::normalize(raw);
        let core = Process::launch(&Process::executable(), &storage.data, &storage.cache, false);
        let pending_restore =
            backup::service(&storage.data, &core.client, "backup.finish", &json!({}))
                .unwrap_or_else(|e| {
                    storage.log(&e);
                    Value::Null
                });
        let torrents = Process::launch(&Process::executable(), &storage.data, &storage.cache, true);
        let mut downloads = Downloads::new(&storage.data, torrents.client.clone());
        downloads.configure(&settings);
        let sites = Sites::new(&storage.data);
        sites.configure(&settings);
        let extensions = Extensions::new(&storage.data, core.client.clone());
        native::register().map_err(err)?;
        let env = web::environment(&storage, &settings)?;
        let prefs = Rc::new(RefCell::new(settings.clone()));
        let (work, results) = mpsc::channel();
        let now = Instant::now();
        let mut browser = saved
            .map(Browser::restore)
            .unwrap_or_else(|| Browser::new(false));
        browser.action("configure", &settings);
        if settings["general"]["restoreSession"] == false {
            browser = Browser::restore(browser.snapshot(false, true));
        }
        let mut app = Self {
            storage,
            settings,
            prefs,
            core,
            core_ready: false,
            torrents,
            env,
            downloads,
            extensions,
            sites,
            tracking: Rc::default(),
            windows: BTreeMap::new(),
            main: 0,
            active: 0,
            parked: None,
            retired: vec![],
            serial: 0,
            applied: 0,
            last_sync: Value::Null,
            sign_in: None,
            exit: false,
            save_at: None,
            startup_deadline: Some(now + Duration::from_secs(30)),
            last_housekeeping: now,
            usage: shell::Usage::default(),
            speech: menu::Speech::default(),
            next_backup: now + Duration::from_secs(45),
            tick_count: 0,
            restoring_cookies: false,
            restore_extensions: vec![],
            work,
            results,
            handlers: HashMap::new(),
            #[cfg(debug_assertions)]
            debug: crate::debug::DebugScript::new(),
        };
        let only_app = args.first().is_some_and(|s| s == "--app");
        let private_start = launch::starts_private(&args);
        if only_app || private_start {
            app.parked = Some(browser);
        } else {
            let other = browser.take_windows();
            let main = app.window(browser, false, None)?;
            app.main = main;
            for b in other {
                app.window(b, false, None)?;
            }
            app.active = main;
            native::show(app.windows[&main].hwnd, "activate");
            if args.is_empty() {
                if app.storage.fresh {
                    app.overlay(main, json!({"cmd":"welcome"}));
                } else if app.windows[&main].browser.selected().is_none() {
                    app.command(main, json!({"cmd":"newTab"}));
                }
            }
        }
        app.activate(args, sender.as_deref());
        if app.windows.is_empty() {
            if private_start {
                return Err("Couldn’t open an Incognito window.".into());
            }
            app.regular()?;
        }
        app.restore_profiles(pending_restore);
        shell::refresh(&app.storage.data, &app.settings);
        app.replay();
        let core = app.core.client.clone();
        app.worker(
            move || core.ask("links.tracking", json!({})),
            |a, result| {
                if let Ok(value) = result
                    && let Ok(tracking) = serde_json::from_value(value)
                {
                    a.tracking.replace(tracking);
                }
            },
        );
        native::pump(&mut app).map_err(err)?;
        app.save();
        if app.settings["privacy"]["clearHistoryOnQuit"] == true {
            app.core.client.tell("history.clear", json!({"now":true}));
            let _ = std::fs::copy(
                app.storage.data.join("session.json"),
                app.storage.data.join("session-backup.json"),
            );
        }
        app.core.client.tell("host.save", json!({}));
        app.storage.finish();
        for window in app.windows.values() {
            window.save_app_position(&app.storage);
        }
        app.windows.clear();
        shell::quitting();
        Ok(())
    }

    fn worker(
        &mut self,
        task: impl FnOnce() -> Reply + Send + 'static,
        finish: impl FnOnce(&mut App, Reply) + 'static,
    ) {
        self.serial += 1;
        let id = self.serial;
        self.handlers.insert(id, Box::new(finish));
        let channel = self.work.clone();
        thread::spawn(move || {
            let answer = std::panic::catch_unwind(std::panic::AssertUnwindSafe(task))
                .unwrap_or_else(|_| Err("The operation stopped unexpectedly.".into()));
            let _ = channel.send((id, answer));
        });
    }

    fn replay(&mut self) {
        self.core.client.tell(
            "host.settings",
            json!({"savesHistory":self.settings["privacy"]["saveHistory"]}),
        );
        self.core.client.tell("search.prepare", json!({}));
        self.last_sync = Value::Null;
        self.sync();
    }
    fn sync(&mut self) {
        if self.storage.recovery >= 2 {
            return;
        }
        if let Some(w) = self.windows.get(&self.main) {
            let mut sidebar = w.browser.sidebar(self.applied);
            if sidebar != self.last_sync {
                self.last_sync = sidebar.clone();
                sidebar["changed"] = json!(true);
                self.core.client.tell("sidebar.update", sidebar);
            }
        }
    }

    fn save_soon(&mut self) {
        self.save_at
            .get_or_insert_with(|| Instant::now() + Duration::from_secs(1));
    }
    fn save(&mut self) {
        self.save_at = None;
        if self.storage.recovery >= 3 {
            return;
        }
        let keep = self.settings["general"]["restoreSession"] != false;
        let history = self.settings["privacy"]["clearHistoryOnQuit"] != true;
        let mut saved = if let Some(w) = self.windows.get(&self.main) {
            w.snapshot(keep, history)
        } else if let Some(parked) = &self.parked {
            parked.snapshot(keep, history)
        } else {
            return;
        };
        if keep && (self.main != 0 || self.windows.values().any(|w| !w.private && w.app.is_none()))
        {
            saved["windows"] = Value::Array(
                self.windows
                    .iter()
                    .filter(|(k, w)| **k != self.main && !w.private && w.app.is_none())
                    .map(|(_, w)| w.snapshot(true, history))
                    .collect(),
            );
        }
        if let Err(e) = storage::save(&self.storage.data.join("session.json"), &saved) {
            self.storage.log(&format!("Saving session: {e}"));
            self.toast(self.active, "Couldn’t save your tabs and spaces.");
        }
        self.sync();
    }
    fn core_event(&mut self, event: Value) {
        let data = &event["data"];
        match text(&event["event"]) {
            "ready" => {
                self.core_ready = true;
                self.replay();
            }
            "log" => self.storage.log(text(&event["message"])),
            "stopped" => {
                self.core_ready = false;
                self.storage.log("tuff-core stopped");
            }
            "toast" => self.toast(self.active, text(&data["text"])),
            "data.damaged" | "data.saveFailed" => self.toast(
                self.active,
                &format!("Couldn’t read or save {}.", text(&data["title"])),
            ),
            "sidebar.apply" => {
                if self.storage.recovery < 2
                    && let Some(w) = self.windows.get_mut(&self.main)
                {
                    self.applied = w.browser.apply_sync(data);
                    w.dirty = true;
                    self.save();
                }
            }
            "tabs.open" | "sync.signIn" if is_web(text(&data["url"])) => {
                if let Ok(k) = self.regular() {
                    self.model(k, "open", data);
                    if event["event"] == "sync.signIn"
                        && let Some(tab) = self.windows[&k].browser.selected()
                    {
                        self.sign_in = Some((tab, text(&data["tab"]).into()));
                    }
                }
            }
            _ => {}
        }
    }
    fn tick(&mut self) {
        while let Ok((id, result)) = self.results.try_recv() {
            if let Some(finish) = self.handlers.remove(&id) {
                finish(self, result);
            }
        }
        while let Ok(event) = self.core.events.try_recv() {
            self.core_event(event);
        }
        while let Ok(event) = self.torrents.events.try_recv() {
            let name = text(&event["event"]);
            if name == "log" {
                self.storage.log(text(&event["message"]));
            } else {
                self.downloads.event(name, &event["data"]);
            }
        }
        self.tick_count += 1;
        if self.tick_count.is_multiple_of(3) {
            for command in self.storage.incoming() {
                let args = list(&command["args"])
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                self.activate(args, command["sender"].as_str());
            }
            self.downloads.tick();
            if let Some(folder) = self.downloads.take_folder() {
                self.setting(&json!(["downloads", "folderPath"]), json!(folder));
            }
            if let Some(path) = self.downloads.take_offer() {
                self.offer(self.active, &path);
            }
            if let Some((name, private)) = self.downloads.take_started()
                && let Some((&k, _)) = self.windows.iter().find(|(_, w)| w.private == private)
            {
                self.toast(k, &format!("Downloading {name}"));
            }
            self.retired.retain(|v| self.downloads.needs(&v.web));
            if self.storage.recovery < 2 {
                self.extensions.tick();
            }
            for w in self.windows.values_mut() {
                for v in w.pages.values_mut() {
                    if let Some(at) = v.start
                        && (at.elapsed() >= Duration::from_secs(3)
                            || self.extensions.ready(&v.profile, w.private))
                        && let Err(e) = v.navigate()
                    {
                        self.storage.log(&err(e));
                    }
                }
            }
        }
        if self.save_at.is_some_and(|d| d <= Instant::now()) {
            self.save();
        }
        if self.startup_deadline.is_some_and(|t| t <= Instant::now()) {
            self.startup_deadline = None;
            self.storage.finish();
        }
        if self.last_housekeeping.elapsed() >= Duration::from_secs(60) {
            self.last_housekeeping = Instant::now();
            self.housekeeping();
        }
        if Instant::now() >= self.next_backup && self.storage.recovery < 2 {
            self.next_backup = Instant::now() + Duration::from_secs(900);
            let (data, core) = (self.storage.data.clone(), self.core.client.clone());
            self.worker(
                move || backup::service(&data, &core, "backup.tick", &json!({})),
                |a, r| {
                    if let Err(e) = r {
                        a.storage.log(&e)
                    }
                },
            );
        }
        #[cfg(debug_assertions)]
        if let Some(w) = self.windows.get(&self.active).filter(|w| w.ready)
            && let Some(chrome) = w.chrome.as_ref()
        {
            let views = w
                .pages
                .values()
                .filter_map(|v| v.bounds.map(|r| (&v.web, r)))
                .collect::<Vec<_>>();
            self.debug.set_views(&chrome.web, &views);
            if let Some(action) = self
                .debug
                .tick(w.hwnd, w.selected().map(|p| &p.web), &w.state)
            {
                if action["cmd"] == "checkPanes" {
                    let visible = !views.is_empty()
                        && views
                            .iter()
                            .all(|(_, rect)| native::pane_in_front(w.hwnd, w.chrome_host, *rect));
                    self.debug.say(if visible {
                        "TUFF_PANES_OK"
                    } else {
                        "FAILED: page is hidden or covered by browser controls"
                    });
                } else if action["cmd"] == "promptResult" {
                    if w.prompts.is_empty()
                        && let Some(view) = w
                            .selected()
                            .filter(|v| v.kind == Kind::Internal("settings"))
                    {
                        let button = if action["accepted"] == true {
                            ".primary"
                        } else {
                            ":not(.primary)"
                        };
                        view.js(&format!("document.querySelector('dialog[open] .actions button{button}')?.click()"));
                    } else {
                        self.overlay(self.active, action);
                    }
                } else {
                    self.command(self.active, action);
                }
            }
        }
    }
}
