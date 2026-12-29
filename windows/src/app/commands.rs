use super::*;
use arboard::Clipboard;

impl App {
    pub(super) fn activate(&mut self, args: Vec<String>, sender: Option<&str>) {
        if args.is_empty() {
            if let Some(w) = self.windows.get(&self.active) {
                native::show(w.hwnd, "activate");
            }
            return;
        }
        for mut action in launch::actions(&args) {
            let cmd = text(&action["cmd"]).to_owned();
            if cmd == "app" {
                if let Some(app) = shell::web_app(
                    &self.storage.data,
                    text(&action["id"]),
                    action["url"].as_str(),
                ) {
                    if let Some((&key, w)) = self
                        .windows
                        .iter()
                        .find(|(_, w)| w.app.as_ref().is_some_and(|old| old["id"] == app["id"]))
                    {
                        native::show(w.hwnd, "activate");
                        if action["url"].is_string() {
                            self.model(key, "navigate", &json!({"url":app["url"]}));
                        }
                        continue;
                    }
                    let mut b = Browser::for_profile(&app);
                    b.action("open", &app);
                    let _ = self.window(b, false, Some(app));
                }
                continue;
            }
            if cmd == "writeTabs" {
                let mut entries = vec![];
                for (index, w) in self
                    .windows
                    .values()
                    .filter(|w| w.app.is_none())
                    .enumerate()
                {
                    let ui = w.browser.ui();
                    for t in w.browser.all_tabs() {
                        let space = list(&ui["spaces"]).iter().find(|s| s["id"] == t["space"]);
                        entries.push(json!({"window":index+1,"incognito":w.private,"id":t["id"],"url":t["url"],"title":t["title"],
                            "space":space.map(|s|&s["name"]),"active":ui["selected"]==t["id"],"loading":t["loading"]}));
                    }
                }
                if let Err(e) = std::fs::write(text(&action["path"]), json!(entries).to_string()) {
                    self.storage.log(&err(e));
                }
                continue;
            }
            if cmd == "newIncognito" || (cmd == "command" && action["name"] == "newIncognito") {
                self.new_window(Browser::new(true), true, &action["url"]);
                continue;
            }
            let Ok(mut k) = self.regular() else { continue };
            if cmd == "link" {
                let url = text(&action["url"]);
                if let Some(space) = shell::destination(&self.storage.data, url, sender) {
                    match self.main_window() {
                        Ok(main) => k = main,
                        Err(e) => {
                            self.toast(k, &e);
                            continue;
                        }
                    }
                    self.model(k, "space", &json!({"id":space}));
                }
                self.open(k, url, false);
            } else {
                if let Some(id) = action["id"].as_str() {
                    if cmd == "space" {
                        let ui = self.windows[&k].browser.ui();
                        if let Some(space) = list(&ui["spaces"])
                            .iter()
                            .find(|s| text(&s["name"]).eq_ignore_ascii_case(id))
                        {
                            action["id"] = space["id"].clone();
                        }
                    } else if let Some((&owner, _)) = self.windows.iter().find(|(_, w)| {
                        w.browser
                            .all_tabs()
                            .iter()
                            .any(|t| text(&t["id"]).eq_ignore_ascii_case(id))
                    }) {
                        k = owner;
                        action["id"] = json!(id.to_ascii_uppercase());
                    }
                }
                if cmd == "command" {
                    if !list(&settings::commands(&self.settings))
                        .iter()
                        .any(|c| c["id"] == action["name"])
                    {
                        continue;
                    }
                    action["cmd"] = action["name"].clone();
                }
                if cmd == "reopen" {
                    action["cmd"] = json!("reopenTab");
                }
                self.command(k, action);
            }
            if !matches!(
                cmd.as_str(),
                "newWindow" | "newIncognito" | "close" | "back" | "forward" | "reload"
            ) && let Some(w) = self.windows.get(&k)
            {
                native::show(w.hwnd, "activate");
            }
        }
    }
    pub(super) fn prompt(
        &mut self,
        k: usize,
        mut data: Value,
        answer: impl FnOnce(&mut App, bool, Vec<String>) + 'static,
    ) {
        data["cmd"] = json!("prompt");
        if let Some(w) = self.windows.get_mut(&k) {
            w.prompts.push_back((data.clone(), Box::new(answer)));
            if w.prompts.len() == 1 {
                w.show(data);
            }
        } else {
            answer(self, false, vec![]);
        }
    }
    fn accept(&mut self, k: usize, msg: &Value) {
        let Some(w) = self.windows.get_mut(&k) else {
            return;
        };
        let Some((_, answer)) = w.prompts.pop_front() else {
            return;
        };
        // A callback that starts a new queue shows its own first prompt.
        let queued = !w.prompts.is_empty();
        let values = list(&msg["values"])
            .iter()
            .map(|v| text(v).into())
            .collect();
        answer(self, msg["accepted"] == true, values);
        if queued
            && let Some(w) = self.windows.get_mut(&k)
            && let Some((data, _)) = w.prompts.front()
        {
            w.show(data.clone());
        }
    }

    pub(super) fn setting(&mut self, path: &Value, value: Value) {
        let mut settings = self.settings.clone();
        let parts = list(path);
        let Some(group) = parts.first().and_then(Value::as_str) else {
            return;
        };
        if settings::defaults().get(group).is_none() {
            return;
        }
        if parts.len() == 1 {
            settings[group] = value;
        } else if parts.len() == 2
            && let Some(key) = parts[1].as_str()
        {
            settings[group][key] = value;
        } else {
            return;
        }
        self.configure(settings);
    }
    pub(super) fn configure(&mut self, raw: Value) {
        let settings = settings::normalize(raw);
        if let Err(e) = storage::save(&self.storage.data.join("settings.json"), &settings) {
            self.toast(self.active, &err(e));
            return;
        }
        if self.settings["privacy"]["shareUsageStats"] != settings["privacy"]["shareUsageStats"] {
            self.usage.update(&self.storage.data, &settings);
        }
        self.settings = settings;
        self.prefs.replace(self.settings.clone());
        self.sites.configure(&self.settings);
        self.downloads.configure(&self.settings);
        if self.storage.recovery < 2 {
            self.extensions.configure(&self.settings);
        }
        for w in self.windows.values_mut() {
            w.browser.action("configure", &self.settings);
            for v in w.pages.values_mut() {
                let _ = v.configure(&self.settings);
                v.viewer.configure(&self.settings, w.private);
            }
            w.dirty = true;
        }
        self.core.client.tell(
            "host.settings",
            json!({"savesHistory":self.settings["privacy"]["saveHistory"]}),
        );
        self.save_soon();
    }

    pub(super) fn offer(&mut self, k: usize, address: &str) {
        let Some(w) = self.windows.get(&k) else {
            return;
        };
        let private = w.private;
        let value = address.to_owned();
        let accept = move |a: &mut App| match a.downloads.offer(&value, private) {
            Ok(true) => a.open(k, "tuff://downloads", false),
            Err(e) => a.toast(k, &e),
            _ => {}
        };
        if let Some(card) = self
            .downloads
            .offer_confirmation(&json!({"cmd":"dl.add","text":address,"isPrivate":private}))
        {
            self.prompt(k, card, move |a, ok, _| {
                if ok {
                    accept(a);
                }
            });
        } else {
            accept(self);
        }
    }

    pub(super) fn open(&mut self, k: usize, url: &str, background: bool) {
        if Downloads::is_torrent_url(url) {
            self.offer(k, url);
            return;
        }
        if !allowed(url) {
            self.toast(k, "Tuff can’t open this address.");
            return;
        }
        self.model(k, "open", &json!({"url":url,"background":background}));
    }

    fn navigate(&mut self, k: usize, msg: Value) {
        let input = text(&msg["url"]).trim().to_owned();
        if input.is_empty() {
            return;
        }
        let cmd = text(&msg["cmd"]).to_owned();
        let background = settings::background_link(&self.settings, &msg);
        let Some(w) = self.windows.get(&k) else {
            return;
        };
        let target = w.browser.selected();
        let go = move |app: &mut App, answer: Reply| {
            let Ok(Value::String(url)) = answer else {
                return;
            };
            if Downloads::is_torrent_url(&url) {
                app.offer(k, &url);
                return;
            }
            if !allowed(&url) {
                app.toast(k, "Tuff can’t open this address.");
                return;
            }
            if cmd == "go"
                && let Some(id) = target
            {
                app.replace_page(k, id, "navigate", Some(url));
            } else if cmd == "split" {
                app.model(k, "split", &json!({"url":url}));
            } else {
                app.open(k, &url, background);
            }
        };
        if allowed(&input) || Downloads::is_torrent_url(&input) {
            go(self, Ok(json!(input)));
        } else {
            let core = self.core.client.clone();
            let settings = self.settings.clone();
            self.worker(
                move || Ok(json!(pages::resolve(&core, &settings, &input))),
                go,
            );
        }
    }

    // Closing a controller bypasses the editor's beforeunload handler. Check
    // the original view again when the user answers, even if focus moved.
    fn replace_page(&mut self, k: usize, id: String, cmd: &'static str, url: Option<String>) {
        let Some(w) = self.windows.get(&k) else {
            return;
        };
        let dirty = w.pages.get(&id).filter(|v| v.viewer.dirty());
        if let Some(view) = dirty {
            let tab = w.tab(&id).unwrap_or_default();
            if (cmd == "back" && tab["canGoBack"] != true)
                || (cmd == "forward" && tab["canGoForward"] != true)
                || url.as_ref() == Some(&view.address)
            {
                return;
            }
        }
        let replace = move |app: &mut App| {
            let reload = cmd == "reload";
            if !reload && !app.model(k, cmd, &json!({"id":id,"url":url})) {
                return;
            }
            // Traversal outside the live list needs a new view. Navigating
            // the old one would append a visit and erase Forward.
            if cmd != "navigate"
                && let Some(w) = app.windows.get_mut(&k)
            {
                w.unload(&id, &app.downloads, &mut app.retired);
                w.dirty = true;
            }
        };
        if let Some(view) = dirty {
            let tag = view.tag;
            let card = json!({"title":"Discard unsaved changes?", "message":"Leaving the editor will discard your changes.", "confirm":"Discard", "destructive":true});
            self.prompt(k, card, move |app, ok, _| {
                if ok && app.view(tag).is_some() {
                    replace(app);
                }
            });
        } else {
            replace(self);
        }
    }

    pub(super) fn close_window(&mut self, k: usize) {
        if self.windows.len() == 1 {
            self.exit = true;
            return;
        }
        let Some(mut w) = self.windows.remove(&k) else {
            return;
        };
        for (_, answer) in w.prompts.drain(..) {
            answer(self, false, vec![]);
        }
        if !w.private && w.app.is_none() {
            w.browser.park(native::placement(w.hwnd));
        }
        w.chrome = None;
        w.pages.clear();
        unsafe {
            let _ = DestroyWindow(w.hwnd);
        }
        if k == self.main {
            self.parked = Some(w.browser);
            self.main = 0;
        } else if !w.private && w.app.is_none() {
            if let Some(main) = self.windows.get_mut(&self.main) {
                main.browser.remember_window(&w.browser);
            } else if let Some(main) = &mut self.parked {
                main.remember_window(&w.browser);
            }
        }
        if w.private && !self.windows.values().any(|w| w.private) {
            self.sites.forget_private();
            self.extensions.forget_private();
            self.downloads.forget_private();
        }
        if self.active == k {
            self.active = *self.windows.keys().next().unwrap();
        }
        self.save_soon();
    }
    pub(super) fn close_request(&mut self, k: usize, cmd: &str, confirmed: bool) {
        let restart = matches!(cmd, "backup.restart" | "updates.restart");
        let all = restart || cmd == "quit";
        let quitting = all || self.windows.len() == 1;
        let dirty = self
            .windows
            .iter()
            .any(|(key, w)| (*key == k || all) && w.pages.values().any(|p| p.viewer.dirty()));
        let busy = quitting && self.downloads.running(false) + self.downloads.running(true) > 0;
        if !confirmed
            && (dirty || busy || quitting && self.settings["behavior"]["confirmQuit"] == true)
        {
            let card = json!({"title":if dirty{"Discard unsaved changes?"}else if busy{"Quit during downloads?"}else{"Quit Tuff?"},
            "message":if dirty{"Changes in the editor will be lost."}else if busy{"Active downloads will be interrupted."}else{"All Tuff windows will close."},
            "confirm":if restart{"Restart"}else if quitting{"Quit"}else{"Discard"},"destructive":dirty||busy});
            let cmd = cmd.to_owned();
            self.prompt(k, card, move |a, ok, _| {
                if ok {
                    a.close_request(k, &cmd, true);
                }
            });
        } else if all {
            if restart && let Err(e) = shell::restart(&self.storage.data, cmd == "updates.restart")
            {
                self.toast(k, &format!("Couldn’t restart Tuff. {e}"));
                return;
            }
            self.exit = true;
        } else {
            if self.windows.len() > 1
                && let Some(w) = self.windows.get(&k)
            {
                w.save_app_position(&self.storage);
            }
            self.close_window(k);
        }
    }

    fn close_tabs(&mut self, k: usize, cmd: &str, target: Option<&str>) {
        let w = &self.windows[&k];
        let group = w.browser.close_targets(cmd, target);
        let dirty = group
            .iter()
            .any(|id| w.pages.get(id).is_some_and(|v| v.viewer.dirty()));
        let remove = cmd == "remove";
        let close = move |app: &mut App| {
            if let Some(w) = app.windows.get_mut(&k)
                && w.browser.close_tabs(&group, remove, true)
            {
                // A pin or favourite keeps its ID even when its page is unloaded.
                for id in &group {
                    w.unload(id, &app.downloads, &mut app.retired);
                }
                w.dirty = true;
                if !w.private {
                    app.save_soon();
                }
            }
        };
        if dirty {
            let card = json!({"title":"Discard unsaved changes?", "message":"Unsaved edits in the tabs you close will be lost.", "confirm":"Discard", "destructive":true});
            self.prompt(k, card, move |app, ok, _| {
                if ok {
                    close(app);
                }
            });
        } else {
            close(self);
        }
    }

    fn install_app(&mut self, k: usize) -> Result<(), String> {
        let w = &self.windows[&k];
        let v = w
            .selected()
            .filter(|v| v.kind == Kind::Site && is_web(&v.address))
            .ok_or("Choose a website first.")?;
        if w.private {
            return Err("A private page can’t be installed.".into());
        }
        let tag = v.tag;
        let mut params = json!({"url":v.address,"profileId":v.profile});
        viewer::tools::world(&v.web, move |web, context| {
            viewer::tools::evaluate(
                web,
                context,
                shell::APP_INFO_SCRIPT.into(),
                move |web, page| {
                    params["page"] = page;
                    viewer::tools::cdp(web, "Page.getAppManifest", json!({}), move |_, manifest| {
                        params["manifest"] = manifest;
                        defer(move |a| {
                            if a.view(tag).is_none_or(|v| v.address != params["url"]) {
                                return;
                            }
                            let plan =
                                match shell::service(&a.storage.data, "webApps.plan", &params) {
                                    Ok(p) => p,
                                    Err(e) => return a.toast(k, &e),
                                };
                            let card = json!({"title":"Install Page as App","message":plan["startUrl"],"confirm":"Install",
                            "fields":[{"label":"Name","value":plan["name"]}]});
                            a.prompt(k, card, move |a, ok, fields| {
                                if !ok || a.view(tag).is_none_or(|v| v.address != params["url"]) {
                                    return;
                                }
                                params["name"] = json!(fields.first());
                                let data = a.storage.data.clone();
                                a.worker(
                                    move || shell::service(&data, "webApps.install", &params),
                                    move |a, r| match r {
                                        Err(e) => a.toast(k, &e),
                                        Ok(_) => a.toast(k, "App installed"),
                                    },
                                );
                            });
                        });
                        Ok(())
                    })
                },
            )
        })
    }

    fn toggle_panel(&mut self, k: usize) {
        let w = &self.windows[&k];
        let candidates = self.extensions.running(&w.browser.profile(), w.private);
        let state = w.browser.ui();
        let panels: Vec<_> = list(&candidates)
            .iter()
            .filter(|e| e["panel"].is_string())
            .collect();
        if let Some(tab) = list(&state["tabs"]).iter().find(|t| {
            list(&state["split"]).contains(&t["id"])
                && panels.iter().any(|e| e["panel"] == t["url"])
        }) {
            self.model(k, "close", &json!({"id":tab["id"],"record":false}));
            return;
        }
        if panels.is_empty() {
            self.toast(k, "None of the enabled extensions has a side panel.");
            return;
        }
        let open = move |a: &mut App, url: &Value| {
            a.model(k, "split", &json!({"url":url}));
        };
        if panels.len() == 1 {
            open(self, &panels[0]["panel"]);
            return;
        }
        let names: Vec<_> = panels.iter().map(|e| &e["name"]).collect();
        let urls: Vec<_> = panels.iter().map(|e| e["panel"].clone()).collect();
        let prompt = json!({"title":"Open Extension Panel","fields":[{"label":"Extension","choices":names}],"confirm":"Open"});
        self.prompt(k, prompt, move |a, ok, fields| {
            if ok
                && let Some(url) = fields
                    .first()
                    .and_then(|s| s.parse::<usize>().ok())
                    .and_then(|i| urls.get(i))
            {
                open(a, url);
            }
        });
    }

    fn new_window(&mut self, browser: Browser, private: bool, url: &Value) {
        let key = match self.window(browser, private, None) {
            Ok(key) => key,
            Err(e) => {
                self.storage.log(&e);
                self.toast(self.active, &e);
                return;
            }
        };
        if !private && self.main == 0 {
            self.main = key;
        }
        if url.is_string() {
            self.command(key, json!({"cmd":"open","url":url}));
        } else {
            self.command(key, json!({"cmd":"newTab"}));
        }
    }

    pub(super) fn command(&mut self, k: usize, msg: Value) {
        let Some(w) = self.windows.get_mut(&k) else {
            return;
        };
        let cmd = text(&msg["cmd"]);
        if w.app.is_some() {
            match cmd {
                "close" | "closeTab" => return self.close_request(k, "closeWindow", false),
                "newTab" | "openLocation" | "open" | "go" | "settings" | "bookmarks"
                | "history" | "downloads" | "extensions" | "toggleSidePanel" => {
                    if let Ok(key) = self.regular() {
                        native::show(self.windows[&key].hwnd, "activate");
                        self.command(key, msg);
                    }
                    return;
                }
                _ => {}
            }
        }
        let id = msg["id"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| w.browser.selected())
            .unwrap_or_default();
        let private = w.private;
        let profile = w.browser.profile();
        match cmd {
            "autofill" => {
                let Some(v) = w.selected().filter(|v| v.kind == Kind::Site) else { return };
                let tag = v.tag;
                let origin = url::Url::parse(&v.address).ok().map(|u| u.origin().ascii_serialization());
                let params = json!({"origin":origin,"profile":v.profile,"private":private,
                    "passwords":self.settings["privacy"]["passwords"],"contacts":self.settings["privacy"]["contactAutofill"]});
                crate::vault::autofill(w.hwnd, v.web.clone(), self.core.client.clone(), params, move |result| {
                    defer(move |a| {
                        if let Some(v) = a.view(tag) {
                            v.focus();
                            if let Err(e) = result {
                                a.toast(k, &e);
                            }
                        }
                    })
                });
            }
            "ready" => {
                w.ready = true;
                w.dirty = true;
            }
            "layout" => w.layout(&msg),
            "welcomeDone" => self.save_soon(),
            "focusPage" => {
                if let Some(p) = w.selected() {
                    p.focus();
                }
            }
            "promptResult" => self.accept(k, &msg),
            "pageContextResult" => {
                if let Some(menu) = w.context_menu.take() {
                    let command = msg["command"].as_i64().and_then(|n| i32::try_from(n).ok());
                    if let Err(e) = menu.select(command, &mut self.speech) {
                        w.show(json!({"cmd":"toast","message":format!("Couldn't read the selection. {e}")}));
                    }
                    if let Some(p) = w.selected() {
                        p.focus();
                    }
                }
            }
            "key" => {
                let key = text(&msg["keys"]);
                if key == "Escape" {
                    w.show(json!({"cmd":"escape"}));
                } else if let Some(name) = settings::shortcut(&self.settings, key) {
                    self.command(k, json!({"cmd":name}));
                }
            }
            "newTab" | "open" | "go" | "split" if msg["url"].is_string() => self.navigate(k, msg),
            "openFile" => {
                if let Some(file) = rfd::FileDialog::new().pick_file()
                    && let Ok(url) = url::Url::from_file_path(file)
                {
                    self.open(k, url.as_str(), false);
                }
            }
            "newTab" => {
                self.model(k, "prepareNewTab", &Value::Null);
                self.overlay(k, msg);
            }
            "openLocation" | "menu" | "type" | "find" | "findNext" | "findPrevious" | "welcome" | "escape" => w.show(msg),
            "split" if msg["id"].is_null() => w.show(msg),
            "newFolder" | "newSpace" | "newProfile" if msg["name"].is_null() => w.show(msg),
            "rename" if msg["title"].is_null() => w.show(msg),
            "suggest" => {
                let query = text(&msg["query"]).to_owned();
                let mut settings = self.settings.clone();
                settings["private"] = json!(private);
                let core = self.core.client.clone();
                let tabs = w.browser.all_tabs();
                let q = query.clone();
                self.worker(
                    move || Ok(Value::Array(pages::suggestions(&core, &settings, &profile, &tabs, &q))),
                    move |a, r| {
                        if let Ok(items) = r {
                            a.overlay(k, json!({"cmd":"suggestions","query":query,"items":items}));
                        }
                    },
                );
            }
            "setting" => self.setting(&msg["path"], msg["value"].clone()),
            "toggleLayout" => {
                let field = if private { "incognitoLayout" } else { "layout" };
                let horizontal = self.settings["tabs"][field] == "horizontal";
                self.setting(&json!(["tabs", field]), json!(if horizontal { "vertical" } else { "horizontal" }));
            }
            "toggleTopBar" => self.setting(&json!(["behavior", "hideTopBar"]), json!(self.settings["behavior"]["hideTopBar"] != true)),
            "bookmarksBar" => self.setting(&json!(["tabs", "showBookmarksBar"]), json!(self.settings["tabs"]["showBookmarksBar"] != true)),
            "newWindow" | "newIncognito" => {
                let incognito = cmd == "newIncognito";
                let state = w.browser.ui();
                if !incognito && self.parked.is_some() {
                    match self.main_window() {
                        Ok(key) if msg["url"].is_string() => self.command(key, json!({"cmd":"open","url":msg["url"]})),
                        Ok(_) => {}
                        Err(e) => self.toast(k, &e),
                    }
                    return;
                }
                let browser = if incognito {
                    Browser::new(true)
                } else if !private && let Some(p) = list(&state["profiles"]).iter().find(|p| p["id"] == profile) {
                    Browser::for_profile(p)
                } else {
                    Browser::new(false)
                };
                self.new_window(browser, incognito, &msg["url"]);
            }
            "reopenWindow" => {
                if self.parked.is_some() {
                    if let Err(e) = self.main_window() {
                        self.toast(k, &e);
                    }
                } else if let Some(browser) = self.windows.get_mut(&self.main).and_then(|m| m.browser.reopen_window()) {
                    let _ = self.window(browser, false, None);
                }
            }
            "closeDuplicates" => self.close_duplicates(k),
            "setProfile" | "deleteProfile" | "deleteSpace" | "spaces.update" | "spaces.remove"
            | "profiles.remove" | "clearTabs" | "deleteFolder" | "newFolder" | "move"
            | "favorite" | "pin" | "goHome" => {
                if let Err(e) = self.change_layout(k, cmd, &msg) {
                    self.toast(k, &e);
                }
            }
            "close" | "closeTab" | "remove" if msg["id"].is_null() || msg["id"].is_string() => self.close_tabs(k, cmd, msg["id"].as_str()),
            "closeWindow" | "quit" => self.close_request(k, cmd, false),
            "allToFront" => {
                for w in self.windows.values() {
                    native::show(w.hwnd, "activate");
                }
            }
            "maximize" | "minimize" => native::show(w.hwnd, cmd),
            "fullScreen" => native::full_screen(w),
            "settings" | "about" | "shortcuts" | "extensions" | "import" | "checkUpdates" | "whatsNew" => {
                let page = match cmd {
                    "settings" => msg["page"].as_str().unwrap_or("general"),
                    "checkUpdates" | "whatsNew" => "about",
                    _ => cmd,
                };
                let url = format!("tuff://settings#{page}");
                if let Some(id) = w.browser.settings_tab() {
                    if let Some(view) = w.pages.get(&id).filter(|v| v.address == url) {
                        // The Settings sidebar can change sections without changing the URL.
                        view.post(json!({"cmd":"show","page":page}));
                    }
                    self.model(k, "select", &json!({"id":id}));
                    self.model(k, "navigate", &json!({"id":id,"url":url}));
                } else {
                    self.open(k, &url, false);
                }
            }
            "downloads" | "history" | "bookmarks" => self.open(k, &format!("tuff://{cmd}"), false),
            "clearHistory" => self.prompt(k, json!({"title":"Clear browsing history?","message":"All visits and recently closed tabs in this profile will be removed.","confirm":"Clear","destructive":true}), move |a, ok, _| {
                if ok {
                    a.clear_history(k, &profile);
                }
            }),
            "installApp" => {
                if let Err(e) = self.install_app(k) {
                    self.toast(k, &e);
                }
            }
            "toggleSidePanel" => self.toggle_panel(k),
            "bookmark" | "newBookmarkFolder" => {
                let folder = cmd == "newBookmarkFolder";
                let tab = w.tab(&id).unwrap_or_default();
                let url = text(&tab["url"]).to_owned();
                if !folder && !is_web(&url) {
                    self.toast(k, "Open a website first.");
                    return;
                }
                let card = json!({"title":if folder{"New Bookmark Folder"}else{"Bookmark This Page"},
                    "message":url,"confirm":"Save","fields":[{"label":"Name","value":tab["title"]}]});
                self.prompt(k, card, move |a, ok, fields| {
                    if ok {
                        let name = fields.first().cloned().unwrap_or_default();
                        let core = a.core.client.clone();
                        a.worker(
                            move || if folder { core.ask("bookmarks.addFolder", json!({"profile":profile,"name":name})) } else { pages::add_bookmark(&core, &profile, &url, &name) },
                            move |a, r| {
                                if let Err(e) = r {
                                    a.toast(k, &e);
                                } else {
                                    a.refresh_bookmarks();
                                    a.toast(k, "Saved");
                                }
                            },
                        );
                    }
                });
            }
            "importBookmarks" => self.command(k, json!({"cmd":"settings","page":"import"})),
            "exportBookmarks" => self.export_bookmarks(k, &profile),
            "extensionAdd" | "extension" => {
                let method = if cmd == "extensionAdd" { "extensions.add" } else { "extensions.open" };
                let mut args = msg.clone();
                args["profile"] = json!(profile);
                args["isPrivate"] = json!(private);
                match self.extensions.action(method, &args) {
                    Ok(Value::String(url)) if url.starts_with("chrome-extension://") => self.open(k, &url, false),
                    Ok(_) => self.command(k, json!({"cmd":"extensions"})),
                    Err(e) => self.toast(k, &e),
                }
            }
            "pasteAndGo" => {
                if let Ok(url) = Clipboard::new().and_then(|mut cb| cb.get_text()) {
                    self.navigate(k, json!({"cmd":"go","url":url}));
                }
            }
            "copyLink" | "copyCleanLink" | "copyMarkdown" | "share" | "viewSource" => {
                let tab = w.tab(&id).unwrap_or_default();
                let mut url = text(&tab["url"]).to_owned();
                if cmd == "viewSource" && is_web(&url) {
                    self.open(k, &format!("view-source:{url}"), false);
                    return;
                }
                if (cmd == "copyCleanLink" || self.settings["mods"]["stripTrackingParams"] == true)
                    && let Some(clean) = self.tracking.borrow().clean(&url)
                {
                    url = clean;
                }
                if cmd=="share" {
                    if !is_web(&url) {
                        self.toast(k,"Open a website to share its address.");
                        return;
                    }
                    w.share=None;
                    match native::share(w.hwnd,text(&tab["title"]),&url) {
                        Ok(sheet)=>w.share=Some(sheet),
                        Err(e)=>self.toast(k,&err(e)),
                    }
                    return;
                }
                if cmd == "copyMarkdown" {
                    url = format!("[{}]({url})", text(&tab["title"]));
                }
                if let Ok(mut clipboard) = Clipboard::new() {
                    let _ = clipboard.set_text(url);
                    self.toast(k, "Copied link");
                }
            }
            "taskManager" => unsafe {
                if let Some(v) = w.selected() {
                    let _ = v.web.cast::<ICoreWebView2_6>().and_then(|v| v.OpenTaskManagerWindow());
                }
            },
            "back" | "forward" => {
                let back = cmd == "back";
                let entry = w.browser.adjacent_entry(&id, back);
                if !w.pages.get_mut(&id).is_some_and(|v| v.traverse(back, entry)) {
                    self.replace_page(k, id, if back { "back" } else { "forward" }, None);
                }
            }
            "reload" | "reloadHard" if w.pages.get(&id).is_some_and(|v| v.kind == Kind::File) => {
                self.replace_page(k, id, "reload", None);
            }
            "reload" | "reloadHard" if w.failed.remove(&id).is_some() => w.dirty = true,
            "stop" | "reload" | "reloadHard" | "devTools" | "zoomReset" | "zoomIn" | "zoomOut" | "findText" | "print" | "savePage" | "reader" | "translate" | "zap" | "screenshot" | "screenshotVisible" | "screenshotArea" | "pictureInPicture" | "mediaPlayPause" | "mediaNext" | "mediaPrevious" => {
                if let Some(v) = w.pages.get_mut(&id) {
                    let result = unsafe {
                        match cmd {
                            "stop" => v.web.Stop().map_err(err),
                            "reload" => v.web.Reload().map_err(err),
                            "reloadHard" => v.web.CallDevToolsProtocolMethod(windows::core::w!("Page.reload"), windows::core::w!("{\"ignoreCache\":true}"), None).map_err(err),
                            "devTools" if v.kind == Kind::Site && self.settings["advanced"]["webInspector"] == true => v.web.OpenDevToolsWindow().map_err(err),
                            "findText" => v.find(text(&msg["text"]), msg["backwards"] == true).map_err(err),
                            "zoomReset" | "zoomIn" | "zoomOut" if v.kind != Kind::File => {
                                let mut current = 1.;
                                let _ = v.controller.ZoomFactor(&mut current);
                                let next = match cmd {
                                    "zoomIn" => current + 0.1,
                                    "zoomOut" => current - 0.1,
                                    _ if v.kind == Kind::Site => self.settings["advanced"]["defaultZoom"].as_f64().unwrap_or(1.0),
                                    _ => 1.0,
                                }
                                .clamp(0.25, 5.);
                                let _ = self.sites.set_zoom(&v.address, (cmd != "zoomReset").then_some(next), w.private);
                                v.controller.SetZoomFactor(next).map_err(err)
                            }
                            _ => v.viewer.command(&v.web, cmd, &self.settings),
                        }
                    };
                    if let Err(e) = result {
                        self.toast(k, &e);
                    }
                }
            }
            _ => {
                if !self.model(k, cmd, &msg) {
                    self.storage.log(&format!("No action for {cmd}"));
                }
            }
        }
    }
}

fn allowed(url: &str) -> bool {
    is_web(url)
        || launch::internal(url).is_some()
        || url.starts_with("file:///")
        || url.starts_with("chrome-extension://")
        || url.strip_prefix("view-source:").is_some_and(is_web)
}
