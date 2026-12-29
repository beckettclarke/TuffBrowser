use super::*;
use webview2_com::CallDevToolsProtocolMethodCompletedHandler;

impl Window {
    pub(super) fn selected(&self) -> Option<&View> {
        self.pages.get(&self.browser.selected()?)
    }
    pub(super) fn tab(&self, id: &str) -> Option<Value> {
        self.browser.all_tabs().into_iter().find(|t| t["id"] == id)
    }
    pub(super) fn snapshot(&self, open: bool, history: bool) -> Value {
        let mut saved = self.browser.snapshot(open, history);
        if let Some(pos) = native::placement(self.hwnd) {
            saved["windowPlacement"] = json!(pos);
        }
        saved
    }
    pub(super) fn save_app_position(&self, storage: &Storage) {
        if let Some(app) = &self.app
            && let Some(position) = native::placement(self.hwnd)
            && app["window"] != position
            && let Err(e) = shell::service(
                &storage.data,
                "webApps.window",
                &json!({"id":app["id"],"window":position}),
            )
        {
            storage.log(&format!("Saving the app window: {e}"));
        }
    }
    pub(super) fn unload(&mut self, id: &str, downloads: &Downloads, retired: &mut Vec<View>) {
        self.pending.remove(id);
        self.failed.remove(id);
        if let Some(mut v) = self.pages.remove(id)
            && downloads.needs(&v.web)
        {
            v.move_to(None);
            retired.push(v);
        }
    }

    pub(super) fn resize(&mut self) {
        let rect = native::client(self.hwnd);
        native::place_chrome(self.chrome_host, rect);
        if let Some(chrome) = &mut self.chrome {
            chrome.move_to(Some(rect));
        }
        for v in self.pages.values_mut() {
            unsafe {
                let _ = v.controller.NotifyParentWindowPositionChanged();
            }
        }
    }
    pub(super) fn layout(&mut self, data: &Value) {
        self.panes.clear();
        let scale = data["scale"].as_f64().unwrap_or(1.).clamp(0.5, 8.);
        for pane in list(&data["panes"]) {
            let n = |name: &str| pane[name].as_f64().unwrap_or_default() * scale;
            let rect = RECT {
                left: n("x").round() as i32,
                top: n("y").round() as i32,
                right: (n("x") + n("width")).round() as i32,
                bottom: (n("y") + n("height")).round() as i32,
            };
            self.panes.insert(text(&pane["id"]).into(), rect);
        }
        for (id, page) in &mut self.pages {
            page.move_to(self.panes.get(id).copied());
        }
        native::place_chrome(self.chrome_host, native::client(self.hwnd));
    }
    pub(super) fn show(&mut self, data: Value) {
        if let Some(chrome) = self.chrome.as_ref().filter(|_| self.ready) {
            if !matches!(
                text(&data["cmd"]),
                "suggestions" | "findCount" | "toast" | "layout"
            ) {
                chrome.focus();
            }
            chrome.post(data);
        } else {
            self.initial.push(data);
        }
    }
    pub(super) fn find(&self, tag: Tag) -> Option<&View> {
        self.chrome
            .iter()
            .chain(self.pages.values())
            .find(|v| v.tag == tag)
    }
}

impl App {
    pub(super) fn window(
        &mut self,
        mut browser: Browser,
        private: bool,
        app: Option<Value>,
    ) -> Result<usize, String> {
        browser.action("configure", &self.settings);
        let position = browser.snapshot(true, true);
        let placement = app
            .as_ref()
            .map_or(&position["windowPlacement"], |a| &a["window"]);
        let hwnd = native::create(text(placement)).map_err(err)?;
        let chrome_host = native::chrome_host(hwnd).map_err(|e| {
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
            err(e)
        })?;
        let key = hwnd.0 as usize;
        if let Some(info) = &app {
            shell::identify(hwnd, &self.storage.data, info);
        }
        let paused =
            !private && app.is_none() && (self.storage.recovery >= 2 || self.storage.restored);
        let mut w = Window {
            hwnd,
            chrome_host,
            browser,
            private,
            app,
            chrome: None,
            ready: false,
            dirty: true,
            pages: HashMap::new(),
            pending: HashMap::new(),
            failed: HashMap::new(),
            panes: HashMap::new(),
            initial: vec![],
            share: None,
            media_tab: None,
            context_menu: None,
            prompts: VecDeque::new(),
            restore: None,
            bookmarks: vec![],
            bookmark_profile: String::new(),
            paused,
            state: Value::Null,
        };
        if paused {
            w.initial
                .push(json!({"cmd":"toast","message":"Recovery Mode · Select a tab to load it."}));
        }
        self.active = key;
        self.windows.insert(key, w);
        self.request_view(key, "", "TuffUI", true);
        Ok(key)
    }
    pub(super) fn regular(&mut self) -> Result<usize, String> {
        if self
            .windows
            .get(&self.active)
            .is_some_and(|w| !w.private && w.app.is_none())
        {
            return Ok(self.active);
        }
        self.main_window()
    }

    // A secondary window can be active while the main session is parked.
    pub(super) fn main_window(&mut self) -> Result<usize, String> {
        if self.windows.contains_key(&self.main) {
            return Ok(self.main);
        }
        let mut browser = self.parked.clone().unwrap_or_else(|| Browser::new(false));
        let others = browser.take_windows();
        self.main = self.window(browser, false, None)?;
        self.parked = None;
        for other in others {
            self.window(other, false, None)?;
        }
        self.active = self.main;
        native::show(self.windows[&self.main].hwnd, "activate");
        Ok(self.main)
    }
    pub(super) fn overlay(&mut self, k: usize, data: Value) {
        if let Some(w) = self.windows.get_mut(&k) {
            w.show(data);
        }
    }
    pub(super) fn toast(&mut self, k: usize, message: &str) {
        self.overlay(k, json!({"cmd":"toast","message":message}));
    }
    fn request_view(&mut self, k: usize, id: &str, profile: &str, private: bool) {
        self.serial += 1;
        let tag = Tag {
            window: k,
            serial: self.serial,
        };
        let Some(w) = self.windows.get_mut(&k) else {
            return;
        };
        let (kind, owner) = if id.is_empty() {
            (Kind::Chrome, String::new())
        } else if let Some(tab) = w.tab(id) {
            (
                Kind::of(text(&tab["url"])),
                text(&tab["profile"]).to_owned(),
            )
        } else {
            return;
        };
        w.pending.insert(id.to_owned(), (tag, kind, owner));
        let parent = if kind == Kind::Chrome {
            w.chrome_host
        } else {
            w.hwnd
        };
        if let Err(error) = web::create(&self.env, parent, profile, private, tag) {
            self.created(tag, Err(error), None);
        }
    }

    pub(super) fn created(
        &mut self,
        tag: Tag,
        status: windows::core::Result<()>,
        ctrl: Option<ICoreWebView2Controller>,
    ) {
        let k = tag.window;
        let id = self.windows.get(&k).and_then(|w| {
            w.pending
                .iter()
                .find(|(_, t)| t.0 == tag)
                .map(|(id, _)| id.clone())
        });
        let Some(id) = id else {
            if let Some(ctrl) = ctrl {
                unsafe {
                    let _ = ctrl.Close();
                }
            }
            return;
        };
        // A move between profiles or a change of document type while COM
        // was opening the controller invalidates its storage and permissions.
        let w = self.windows.get_mut(&k).unwrap();
        let (_, kind, profile) = w.pending.remove(&id).unwrap();
        if kind != Kind::Chrome
            && !w.tab(&id).is_some_and(|tab| {
                let url = text(&tab["url"]);
                !matches!(url, "" | "about:blank")
                    && Kind::of(url) == kind
                    && tab["profile"] == profile
            })
        {
            if let Some(ctrl) = ctrl {
                unsafe {
                    let _ = ctrl.Close();
                }
            }
            w.dirty = true;
            return;
        }
        let result = status
            .map_err(err)
            .and_then(|_| ctrl.ok_or_else(|| "Missing WebView2 controller".into()))
            .and_then(|ctrl| self.attach(tag, &id, ctrl));
        if let Err(e) = result {
            self.storage.log(&format!("Opening view: {e}"));
            if id.is_empty() {
                self.exit = true;
                return;
            }
            let w = self.windows.get_mut(&k).unwrap();
            if let Some(tab) = w.tab(&id) {
                w.failed.insert(id.clone(), text(&tab["url"]).into());
            }
            w.browser
                .action("update", &json!({"id":id,"loading":false}));
            w.dirty = true;
            self.toast(k, &e);
        }
    }
    fn attach(&mut self, tag: Tag, id: &str, ctrl: ICoreWebView2Controller) -> Result<(), String> {
        let k = tag.window;
        let w = &self.windows[&k];
        let private = w.private;
        let tab = w.tab(id).unwrap_or_default();
        let url = text(&tab["url"]);
        let kind = if id.is_empty() {
            Kind::Chrome
        } else {
            Kind::of(url)
        };
        let profile = text(&tab["profile"]);
        let mut view = View::new(tag, kind, ctrl, profile.into(), url.into(), self).map_err(err)?;
        view.viewer.configure(&self.settings, private);
        view.viewer.bind_sites(self.sites.clone());
        match kind {
            Kind::Chrome => {
                view.move_to(Some(native::client(w.hwnd)));
                view.html(chrome::html()).map_err(err)?;
                self.windows.get_mut(&k).unwrap().chrome = Some(view);
                return Ok(());
            }
            Kind::Internal(name) => {
                let html = if name == "settings" {
                    settings::html(
                        &self.settings,
                        url.split_once('#').map_or("general", |(_, page)| page),
                    )
                } else {
                    pages::html(name, &self.settings).ok_or("Unknown Tuff page")?
                };
                view.html(html).map_err(err)?;
            }
            Kind::File => view.viewer.open(&view.web, url)?,
            Kind::Site => {
                self.sites
                    .attach(&view.web, &self.settings, private, move |data, answer| {
                        defer(move |a| {
                            if a.view(tag).is_some() {
                                a.prompt(k, data, move |_, ok, fields| answer(ok, fields));
                            } else {
                                answer(false, vec![]);
                            }
                        })
                    })
                    .map_err(err)?;
                self.downloads
                    .attach(&view.web, &self.settings, private)
                    .map_err(err)?;
                if self.storage.recovery < 2
                    && let Err(e) =
                        self.extensions
                            .attach(&view.web, profile, &self.settings, private)
                {
                    self.storage.log(&err(e));
                }
                let zoom = self.sites.page_zoom(&self.settings, url, private);
                unsafe {
                    let _ = view.controller.SetZoomFactor(zoom);
                    if self.settings["mods"]["mediaPlayer"] != false
                        && let Ok(script) = viewer::media_script()
                    {
                        let _ = view
                            .web
                            .AddScriptToExecuteOnDocumentCreated(&HSTRING::from(script), None);
                    }
                }
                if self.storage.recovery >= 2 || self.extensions.ready(profile, private) {
                    view.navigate().map_err(err)?;
                } else {
                    view.start = Some(Instant::now());
                }
            }
        }
        let w = self.windows.get_mut(&k).unwrap();
        view.move_to(w.panes.get(id).copied());
        native::place_chrome(w.chrome_host, native::client(w.hwnd));
        w.pages.insert(id.to_owned(), view);
        w.browser
            .action("update", &json!({"id":id,"awake":true,"loading":true}));
        w.dirty = true;
        Ok(())
    }

    pub(super) fn view(&self, tag: Tag) -> Option<&View> {
        self.windows.get(&tag.window)?.find(tag)
    }

    pub(super) fn render(&mut self) {
        let mut requests = vec![];
        let mut refresh = vec![];
        for (&k, w) in &mut self.windows {
            if !w.dirty || !w.ready {
                continue;
            }
            w.dirty = false;
            let profile = w.browser.profile();
            let mut state = w.browser.ui();
            let selected = text(&state["selected"]).to_owned();
            let tabs = w.browser.all_tabs();
            let matches = |id: &str, v: &View| {
                tabs.iter().any(|t| {
                    let url = text(&t["url"]);
                    t["id"] == id
                        && t["profile"] == v.profile
                        && !matches!(url, "" | "about:blank")
                        && (url == v.address || v.kind == Kind::Site && Kind::of(url) == Kind::Site)
                })
            };
            let stale: Vec<_> = w
                .pages
                .iter()
                .filter(|(id, v)| !matches(id, v))
                .map(|(id, _)| id.clone())
                .collect();
            for id in stale {
                w.unload(&id, &self.downloads, &mut self.retired);
            }
            w.pending
                .retain(|id, _| id.is_empty() || tabs.iter().any(|t| t["id"] == *id));
            let shown = if list(&state["split"]).contains(&state["selected"]) {
                list(&state["split"]).to_vec()
            } else {
                vec![state["selected"].clone()]
            };
            for tab in &tabs {
                let (id, url) = (text(&tab["id"]), text(&tab["url"]));
                if let Some(v) = w.pages.get_mut(id) {
                    v.mute(
                        tab["muted"] == true
                            || self.sites.get(url, "sound", w.private).as_deref() == Some("block"),
                    );
                    if v.address != url {
                        v.address = url.into();
                        if v.start.is_none()
                            && let Err(e) = v.navigate()
                        {
                            self.storage.log(&err(e));
                        }
                    }
                    if !shown.contains(&tab["id"]) {
                        v.move_to(None);
                    }
                } else if !w.paused
                    && !self.restoring_cookies
                    && !matches!(url, "" | "about:blank")
                    && shown.contains(&tab["id"])
                    && !w.pending.contains_key(id)
                    && !w.failed.get(id).is_some_and(|s| s == url)
                {
                    let local = Kind::of(url) != Kind::Site;
                    let name = if local {
                        "TuffInternal".into()
                    } else {
                        profile_name(text(&tab["profile"]))
                    };
                    requests.push((k, id.to_owned(), name, local || w.private));
                }
            }
            let active = tabs.iter().find(|t| t["id"] == selected);
            let title = active
                .map(|tab| tab["customTitle"].as_str().unwrap_or(text(&tab["title"])))
                .unwrap_or_default();
            let label = if title.is_empty() {
                "Tuff".to_owned()
            } else {
                format!("{title} — Tuff")
            };
            unsafe {
                let _ = SetWindowTextW(w.hwnd, &HSTRING::from(label));
            }
            if let Some(tab) = active {
                state["canGoBack"] =
                    json!(tab["canGoBack"] == true || w.selected().is_some_and(|v| v.can_go(true)));
                state["canGoForward"] = json!(
                    tab["canGoForward"] == true || w.selected().is_some_and(|v| v.can_go(false))
                );
            }
            if w.bookmark_profile != profile {
                w.bookmark_profile.clone_from(&profile);
                w.bookmarks.clear();
                if !w.private {
                    refresh.push((k, profile.clone()));
                }
            }
            if self.settings["mods"]["mediaPlayer"] != false {
                if let Some(active) = tabs.iter().find(|t| t["playing"] == true) {
                    w.media_tab = Some(text(&active["id"]).to_owned());
                }
                if let Some(id) = &w.media_tab
                    && w.pages.contains_key(id)
                    && (*id != selected || self.settings["mods"]["mediaPlayerOnItsTab"] != false)
                    && let Some(tab) = tabs.iter().find(|t| t["id"] == *id)
                {
                    state["media"] = json!({"id":id,"title":tab["title"],"playing":tab["playing"]});
                }
            }
            state["standalone"] = json!(w.app.is_some());
            state["settings"] = self.settings.clone();
            state["commands"] = settings::commands(&self.settings);
            state["extensions"] = self.extensions.running(&profile, w.private);
            state["bookmarks"] = Value::Array(w.bookmarks.clone());
            if let Some(chrome) = &w.chrome {
                chrome.js(&chrome::render(&state));
                for msg in std::mem::take(&mut w.initial) {
                    w.show(msg);
                }
            }
            w.state = state;
        }
        for (k, id, name, private) in requests {
            self.request_view(k, &id, &name, private);
        }
        for (k, profile) in refresh {
            let core = self.core.client.clone();
            let p = profile.clone();
            self.worker(
                move || pages::bookmarks(&core, &p).map(chrome::bookmarks),
                move |a, r| {
                    if let Some(w) = a.windows.get_mut(&k)
                        && w.bookmark_profile == profile
                        && let Ok(Value::Array(items)) = r
                    {
                        w.bookmarks = items;
                        w.dirty = true;
                    }
                },
            );
        }
    }

    pub(super) fn change_layout(
        &mut self,
        k: usize,
        cmd: &str,
        data: &Value,
    ) -> Result<(), String> {
        let w = self.windows.get_mut(&k).ok_or("The window closed.")?;
        let edited = w
            .pages
            .iter()
            .filter(|(_, v)| v.viewer.dirty())
            .map(|(id, _)| id.as_str());
        w.browser.change_layout(cmd, data, edited)?;
        w.dirty = true;
        if !w.private && w.app.is_none() {
            self.save_soon();
        }
        Ok(())
    }

    pub(super) fn model(&mut self, k: usize, cmd: &str, data: &Value) -> bool {
        if let Some(w) = self.windows.get_mut(&k)
            && w.browser.action(cmd, data)
        {
            if matches!(
                cmd,
                "select" | "open" | "navigate" | "space" | "reopenTab" | "nextTab" | "previousTab"
            ) {
                w.paused = false;
            }
            w.dirty = true;
            if !w.private && w.app.is_none() {
                self.save_soon();
            }
            return true;
        }
        false
    }

    pub(super) fn page_event(&mut self, tag: Tag, msg: Value) {
        let k = tag.window;
        let Some(view) = self.view(tag) else { return };
        let kind = view.kind;
        let event = text(&msg["event"]);
        if event == "command" {
            self.command(k, msg);
            return;
        }
        if event == "lost" {
            let w = self.windows.get_mut(&k).unwrap();
            if kind == Kind::Chrome {
                w.context_menu = None;
                w.ready = false;
                w.chrome = None;
                // The UI renderer can fail independently of the documents.
                // Keep live editors and hide them until the new layout arrives.
                w.panes.clear();
                for page in w.pages.values_mut() {
                    page.move_to(None);
                }
                if let Some((card, _)) = w.prompts.front() {
                    w.initial.push(card.clone());
                }
                self.request_view(k, "", "TuffUI", true);
            } else if let Some((id, _)) = w.pages.iter().find(|(_, p)| p.tag == tag) {
                let id = id.clone();
                w.pages.remove(&id);
                w.browser.action("sleep", &json!({"id":id}));
                w.dirty = true;
            }
            return;
        }
        if kind == Kind::Chrome {
            if event == "message" {
                self.command(k, msg["data"].clone());
            }
            return;
        }
        let w = &self.windows[&k];
        let Some((id, v)) = w.pages.iter().find(|(_, p)| p.tag == tag) else {
            return;
        };
        let id = id.clone();
        let (profile, address, private) = (v.profile.clone(), v.address.clone(), w.private);
        let mut update = json!({"id":id});
        match event {
            "message" => {
                self.internal(tag, msg["data"].clone(), false);
                return;
            }
            "focus" if w.browser.selected().as_ref() != Some(&id) => {
                self.model(k, "select", &update);
                return;
            }
            "popup" => {
                if msg["automatic"] != true || self.sites.automatic_popups(&address, private) {
                    let background = settings::background_link(&self.settings, &msg);
                    if w.app.is_some() {
                        if let Ok(key) = self.regular() {
                            self.open(key, text(&msg["url"]), background);
                        }
                    } else {
                        self.model(
                            k,
                            "open",
                            &json!({"url":msg["url"],"opener":id,"background":background}),
                        );
                    }
                }
                return;
            }
            "find" => {
                if w.browser.selected().as_ref() == Some(&id)
                    && let Ok(Some(count)) = v.find_count()
                {
                    self.overlay(k, count);
                }
                return;
            }
            "magnet" => {
                self.offer(k, text(&msg["url"]));
                return;
            }
            "starting" => {
                let page = self
                    .windows
                    .get_mut(&k)
                    .unwrap()
                    .pages
                    .get_mut(&id)
                    .unwrap();
                page.navigation_id = msg["navigation"].as_u64();
                page.navigating = true;
                update["loading"] = json!(true);
            }
            "audio" => update["playing"] = msg["playing"].clone(),
            "source" => {
                let url = text(&msg["url"]);
                if url == "about:blank" || url.is_empty() {
                    return;
                }
                let window = self.windows.get_mut(&k).unwrap();
                let page = window.pages.get_mut(&id).unwrap();
                if msg["newDocument"] == true {
                    let zoom = self.sites.page_zoom(&self.settings, url, private);
                    unsafe {
                        let _ = page.controller.SetZoomFactor(zoom);
                    }
                }
                if page.address != url && window.media_tab.as_ref() == Some(&id) {
                    window.media_tab = None;
                    // Clear a paused player when its page is replaced.
                    update["playing"] = json!(false);
                }
                page.address = url.into();
                update["url"] = json!(url);
                if let Some((tab, sign_in)) = &self.sign_in
                    && *tab == id
                {
                    let core = self.core.client.clone();
                    let args = json!({"url":url,"tab":sign_in});
                    let target = id.clone();
                    self.worker(
                        move || core.ask("sync.redirect", args),
                        move |a, r| {
                            if r == Ok(json!(true)) {
                                a.sign_in = None;
                                a.model(k, "close", &json!({"id":target,"record":false}));
                                a.command(k, json!({"cmd":"settings","page":"sync"}));
                            }
                        },
                    );
                }
            }
            "title" => update["title"] = msg["title"].clone(),
            "loaded" | "historyChanged" => {
                // pushState, replaceState and same-document Back can change
                // history without a load. Only the live list tells them apart.
                let navigation = v.navigation_id;
                if event == "historyChanged" {
                    if v.navigating && navigation.is_some() {
                        return; // A document load will read the list at completion.
                    }
                } else {
                    // Canceled navigations can finish after their replacement starts.
                    if kind == Kind::Site && navigation != msg["navigation"].as_u64() {
                        return;
                    }
                    update["loading"] = json!(false);
                }
                let v = self
                    .windows
                    .get_mut(&k)
                    .unwrap()
                    .pages
                    .get_mut(&id)
                    .unwrap();
                v.navigating = false;
                if kind == Kind::Site {
                    v.history_request += 1;
                    let request = v.history_request;
                    unsafe {
                        let _ = v.web.CallDevToolsProtocolMethod(
                            windows::core::w!("Page.getNavigationHistory"),
                            windows::core::w!("{}"),
                            &CallDevToolsProtocolMethodCompletedHandler::create(Box::new(
                                move |status, result| {
                                    if status.is_ok()
                                        && let Ok(history) = serde_json::from_str::<Value>(&result)
                                    {
                                        defer(move |a| {
                                            a.page_event(
                                                tag,
                                                json!({"event":"history","history":history,"navigation":navigation,"request":request}),
                                            )
                                        });
                                    }
                                    Ok(())
                                },
                            )),
                        );
                    }
                }
            }
            "historyFailed" => {
                if let Some(page) = self.windows.get_mut(&k).and_then(|w| w.pages.get_mut(&id)) {
                    page.navigating = false;
                }
                self.toast(k, "This history entry is no longer available.");
                return;
            }
            "history"
                if !v.navigating
                    && v.navigation_id == msg["navigation"].as_u64()
                    && Some(v.history_request) == msg["request"].as_u64() =>
            {
                update["liveHistory"] = msg["history"].clone();
            }
            _ => return,
        }
        if !private
            && self.settings["privacy"]["saveHistory"] != false
            && is_web(&address)
            && kind == Kind::Site
            && (event == "loaded" && msg["success"] == true || event == "title")
        {
            let title = if event == "title" {
                msg["title"].clone()
            } else {
                self.windows[&k].tab(&id).unwrap_or_default()["title"].clone()
            };
            self.core.client.tell(
                if event == "title" {
                    "history.title"
                } else {
                    "history.record"
                },
                json!({"profile":profile,"url":address,"title":title}),
            );
        }
        self.model(k, "update", &update);
    }

    pub(super) fn close_duplicates(&mut self, k: usize) {
        let w = &self.windows[&k];
        let mut checked = Vec::new();
        for id in w.browser.duplicate_tabs() {
            let Some(view) = w.pages.get(&id) else {
                checked.push(id);
                continue;
            };
            if view.viewer.dirty() || view.navigating || self.downloads.needs(&view.web) {
                continue;
            }
            if view.kind != Kind::Site {
                checked.push(id);
                continue;
            }
            let tag = view.tag;
            self.sites.when_unedited(&view.web, move || {
                defer(move |app| {
                    if let Some(view) = app.windows.get(&k).and_then(|w| w.pages.get(&id))
                        && view.tag == tag
                        && !view.navigating
                        && !app.downloads.needs(&view.web)
                    {
                        app.model(k, "closeDuplicates", &json!({"checked":[id]}));
                    }
                });
            });
        }
        if !checked.is_empty() {
            self.model(k, "closeDuplicates", &json!({"checked":checked}));
        }
    }

    pub(super) fn housekeeping(&mut self) {
        for w in self.windows.values_mut() {
            w.browser.expire_archive();
            let archive = w.browser.tabs_to_archive();
            let mut candidates = w.browser.tabs_to_unload();
            candidates.extend(archive.iter().cloned());
            candidates.sort_unstable();
            candidates.dedup();
            for id in candidates {
                if let Some(v) = w.pages.get(&id) {
                    if v.kind != Kind::Site
                        || self.downloads.needs(&v.web)
                        || self
                            .sites
                            .get(&v.address, "neverSleep", w.private)
                            .as_deref()
                            == Some("allow")
                    {
                        continue;
                    }
                    let tag = v.tag;
                    self.sites
                        .when_unedited(&v.web, move || defer(move |a| a.sleep(tag)));
                } else if archive.contains(&id) {
                    w.browser.action("archive", &json!({"id":id}));
                    w.dirty = true;
                }
            }
        }
        self.save_soon();
    }
    fn sleep(&mut self, tag: Tag) {
        if let Some(w) = self.windows.get_mut(&tag.window)
            && let Some(id) = w
                .pages
                .iter()
                .find(|(_, p)| p.tag == tag && !p.navigating && !self.downloads.needs(&p.web))
                .map(|(id, _)| id.clone())
        {
            let archive = w.browser.tabs_to_archive().contains(&id);
            if archive || w.browser.tabs_to_unload().contains(&id) {
                w.pages.remove(&id);
                self.model(
                    tag.window,
                    if archive { "archive" } else { "sleep" },
                    &json!({"id":id}),
                );
            }
        }
    }
}
