//! Message routing for the compiled-in documents. No generic bridge to Swift:
//! the source view determines its capabilities, data folder and profile.
use super::*;
use webview2_com::{
    ClearBrowsingDataCompletedHandler, CreateCoreWebView2ControllerCompletedHandler,
};

impl App {
    fn reply(&self, tag: Tag, id: Value, answer: Reply) {
        if let Some(v) = self.view(tag) {
            v.post(match answer {
                Ok(result) => json!({"id":id,"result":result}),
                Err(e) => json!({"id":id,"error":e}),
            });
        }
    }
    pub(super) fn refresh_bookmarks(&mut self) {
        for w in self.windows.values_mut() {
            w.bookmark_profile.clear();
            w.dirty = true;
        }
    }
    pub(super) fn clear_history(&mut self, k: usize, profile: &str) {
        self.core
            .client
            .tell("history.clear", json!({"profile":profile}));
        for w in self.windows.values_mut().filter(|w| !w.private) {
            w.browser
                .action("forgetClosed", &json!({"profile":profile}));
            w.dirty = true;
        }
        if let Some(b) = &mut self.parked {
            b.action("forgetClosed", &json!({"profile":profile}));
        }
        self.save();
        let _ = std::fs::copy(
            self.storage.data.join("session.json"),
            self.storage.data.join("session-backup.json"),
        );
        self.toast(k, "History cleared");
    }
    pub(super) fn export_bookmarks(&mut self, k: usize, profile: &str) {
        let profile = profile.to_owned();
        let core = self.core.client.clone();
        self.worker(
            move || {
                let Some(file) = rfd::FileDialog::new()
                    .set_file_name("Bookmarks.html")
                    .save_file()
                else {
                    return Ok(Value::Null);
                };
                let result = core.ask("bookmarks.export", json!({"profile":profile}))?;
                std::fs::write(
                    file,
                    result["html"].as_str().ok_or("No bookmarks to export.")?,
                )
                .map_err(err)?;
                Ok(json!(true))
            },
            move |a, r| {
                if let Err(e) = r {
                    a.toast(k, &e)
                }
            },
        );
    }

    pub(super) fn internal(&mut self, tag: Tag, message: Value, confirmed: bool) {
        let Some(view) = self.view(tag) else { return };
        let Kind::Internal(name) = view.kind else {
            return;
        };
        let profile = view.profile.clone();
        let k = tag.window;
        let id = message["id"].clone();
        let w = &self.windows[&k];
        let private = w.private;
        if name == "settings" {
            match text(&message["cmd"]) {
                "service" => self.service(
                    tag,
                    id,
                    profile,
                    text(&message["method"]).to_owned(),
                    message["params"].clone(),
                ),
                "setting" | "history" | "clearHistory" | "downloads" | "checkUpdates"
                | "exportBookmarks" | "importBookmarks" | "newSpace" => self.command(k, message),
                "open" if is_web(text(&message["url"])) => {
                    self.open(k, text(&message["url"]), false)
                }
                _ => {}
            }
            return;
        }
        if !message["body"].is_object() {
            return;
        }
        let mut body = message["body"].clone();
        let cmd = text(&body["cmd"]).to_owned();
        if cmd == "open" {
            let url = text(&body["url"]);
            if is_web(url) || launch::internal(url).is_some() || url.starts_with("file:///") {
                if body["newTab"] == true {
                    self.open(k, url, body["background"] == true);
                } else {
                    self.model(k, "navigate", &json!({"url":url,"id":self.tab_id(tag)}));
                }
            }
            self.reply(tag, id, Ok(json!(true)));
            return;
        }
        let permitted = match name {
            "downloads" => cmd.starts_with("dl."),
            "history" => {
                cmd.starts_with("history.")
                    || matches!(cmd.as_str(), "import" | "settings" | "tabSettings")
            }
            "bookmarks" => cmd.starts_with("bm."),
            _ => false,
        };
        if !permitted {
            self.reply(tag, id, Err("Unknown page command.".into()));
            return;
        }
        if !confirmed {
            let card = match cmd.as_str() {
                "history.clear" | "history.deleteRange" | "history.deleteHost" => Some(
                    json!({"title":"Remove browsing history?","message":"The selected visits will be removed from this profile. This can’t be undone.","confirm":"Remove","destructive":true}),
                ),
                "bm.delete" if body["count"].as_u64().unwrap_or(0) > 0 => Some(
                    json!({"title":"Delete this folder?","message":"All bookmarks in this folder will be deleted.","confirm":"Delete","destructive":true}),
                ),
                _ if name == "downloads" => Downloads::confirmation(&body)
                    .or_else(|| self.downloads.offer_confirmation(&body)),
                _ => None,
            };
            if let Some(mut card) = card {
                let entry = card["field"].is_string();
                if entry {
                    card["fields"] = json!([{"label":card["field"],"value":card["initial"]}]);
                }
                self.prompt(k, card, move |a, ok, fields| {
                    if !ok {
                        a.reply(tag, id, Ok(json!(false)));
                        return;
                    }
                    let mut message = message;
                    if entry {
                        message["body"]["name"] = json!(fields.first());
                    }
                    a.internal(tag, message, true);
                });
                return;
            }
        }
        match cmd.as_str() {
            _ if name == "downloads" => {
                body["isPrivate"] = json!(private);
                body["profile"] = json!(profile_name(&profile));
                if let Some(work) = self.downloads.background(&body) {
                    self.worker(work, move |a, result| a.reply(tag, id, result));
                } else {
                    let r = self.downloads.answer(&body);
                    self.reply(tag, id, r);
                }
                return;
            }
            "settings" | "tabSettings" | "import" | "bm.importFile" | "bm.importBrowser" => {
                let page = match cmd.as_str() {
                    "settings" => "privacy",
                    "tabSettings" => "tabs",
                    _ => "import",
                };
                self.command(k, json!({"cmd":"settings","page":page}));
            }
            "bm.exportFile" => self.export_bookmarks(k, &profile),
            "bm.bookmarksBar" => self.command(k, json!({"cmd":"bookmarksBar"})),
            "history.clear" => self.clear_history(k, &profile),
            "history.restoreArchived" | "history.forgetArchived" => {
                let key = if cmd == "history.restoreArchived" {
                    "reopenArchived"
                } else {
                    "forgetArchived"
                };
                self.model(k, key, &body);
            }
            "bm.open" | "bm.openAll" => {
                let core = self.core.client.clone();
                self.worker(
                    move || {
                        pages::bookmark_urls(&core, &profile, text(&body["id"])).map(|u| json!(u))
                    },
                    move |a, r| {
                        let urls = match r {
                            Ok(urls) => urls,
                            Err(e) => {
                                a.reply(tag, id, Err(e));
                                return;
                            }
                        };
                        let count = list(&urls).len();
                        let open = move |a: &mut App, ok: bool, _: Vec<String>| {
                            if ok {
                                for (i, url) in list(&urls).iter().enumerate() {
                                    a.open(k, text(url), i != 0);
                                }
                            }
                            a.reply(tag, id, Ok(json!(ok)));
                        };
                        if count > 12 {
                            a.prompt(
                                k,
                                json!({"title":format!("Open {count} tabs?"),"confirm":"Open"}),
                                open,
                            );
                        } else {
                            open(a, true, vec![]);
                        }
                    },
                );
                return;
            }
            _ => {
                let core = self.core.client.clone();
                let prefs = self.settings.clone();
                let archived = w.browser.archived().to_vec();
                self.worker(
                    move || pages::answer(&core, &profile, &prefs, &archived, &body),
                    move |a, result| {
                        if matches!(
                            cmd.as_str(),
                            "bm.move" | "bm.edit" | "bm.delete" | "bm.newFolder" | "bm.undo"
                        ) && result.is_ok()
                        {
                            a.refresh_bookmarks();
                        }
                        a.reply(tag, id, result);
                    },
                );
                return;
            }
        }
        self.reply(tag, id, Ok(json!(true)));
    }

    fn tab_id(&self, tag: Tag) -> Option<&str> {
        self.windows
            .get(&tag.window)?
            .pages
            .iter()
            .find(|(_, v)| v.tag == tag)
            .map(|(id, _)| id.as_str())
    }

    fn service(&mut self, tag: Tag, id: Value, profile: String, method: String, mut p: Value) {
        let k = tag.window;
        let private = self.windows[&k].private;
        if !p.is_object() {
            p = json!({});
        }
        if method != "sync.setProfile" {
            p["profile"] = json!(profile);
        }
        p["isPrivate"] = json!(private);
        let r = match method.as_str() {
            "settings.capabilities" => Ok(json!([
                "defaultBrowser",
                "defaultBrowser.status",
                "downloads.choose",
                "downloads.clear",
                "settings.export",
                "settings.import",
                "settings.folder",
                "settings.log",
                "filters.get",
                "filters.save",
                "import.pick",
                "backup.create",
                "backup.restore",
                "sites.list",
                "sites.set",
                "sites.remove",
                "sites.mods.list",
                "sites.mods.set",
                "sites.mods.remove",
                "webApps.list",
                "links.list",
                "updates.status",
                "siteData.clear",
                "backup.cookies",
                "passwords.edit",
                "passwords.copy",
                "cards.edit"
            ])),
            "passwords.edit" | "passwords.copy" | "cards.edit" => {
                crate::vault::service(
                    self.windows[&k].hwnd,
                    self.core.client.clone(),
                    &method,
                    &p,
                    move |data, answer| {
                        defer(move |a| {
                            if a.view(tag).is_some() {
                                a.prompt(k, data, move |_, ok, fields| answer(ok, fields));
                            } else {
                                answer(false, vec![]);
                            }
                        })
                    },
                    move |result| defer(move |a| a.reply(tag, id, result)),
                );
                return;
            }
            "profiles.list" => Ok(self.windows[&k].browser.ui()),
            "profiles.add" | "profiles.rename" | "profiles.remove" | "spaces.add"
            | "spaces.update" | "spaces.remove" | "spaces.switch" => {
                if self.model(k, &method, &p) {
                    Ok(self.windows[&k].browser.ui())
                } else {
                    Err("This change couldn’t be made.".into())
                }
            }
            "extensions.restoreList" => Ok(json!(self.restore_extensions)),
            "extensions.dismissRestore" => {
                if self.ack_restore("extensions") {
                    self.restore_extensions.clear();
                    Ok(json!(true))
                } else {
                    Err("Couldn’t dismiss this list.".into())
                }
            }
            "extensions.list" | "extensions.status" | "extensions.confirm" | "extensions.add"
            | "extensions.set" | "extensions.remove" | "extensions.reload"
            | "extensions.options" | "extensions.open" | "extensions.update" | "filters.get"
            | "filters.save" | "filters.problems" => {
                let result = self.extensions.action(&method, &p);
                if let Ok(Value::String(url)) = &result
                    && matches!(method.as_str(), "extensions.options" | "extensions.open")
                    && url.starts_with("chrome-extension://")
                {
                    self.open(k, url, false);
                }
                if !matches!(method.as_str(), "extensions.status" | "extensions.list") {
                    for w in self.windows.values_mut() {
                        w.dirty = true;
                    }
                }
                result
            }
            "sites.list" | "sites.set" | "sites.remove" | "sites.mods.list" | "sites.mods.set"
            | "sites.mods.remove" => self.sites.service(&method, &p),
            "downloads.clear" => self
                .downloads
                .answer(&json!({"cmd":"dl.clear","isPrivate":private})),
            "siteData.clear" => {
                let kind = if p["kind"] == "cache" {
                    COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE
                } else {
                    COREWEBVIEW2_BROWSING_DATA_KINDS_ALL_SITE
                };
                self.profile_view(k, &profile, move |a, result| {
                    let run = || -> Result<(), String> {
                        let controller = result?;
                        unsafe {
                            let web = controller.CoreWebView2().map_err(err)?;
                            let profile = web
                                .cast::<ICoreWebView2_13>()
                                .and_then(|w| w.Profile())
                                .and_then(|p| p.cast::<ICoreWebView2Profile2>())
                                .map_err(err)?;
                            let key = id.clone();
                            profile
                                .ClearBrowsingData(
                                    kind,
                                    &ClearBrowsingDataCompletedHandler::create(Box::new(
                                        move |status| {
                                            defer(move |a| {
                                                let _ = controller.Close();
                                                a.reply(
                                                    tag,
                                                    key,
                                                    status.map(|_| json!(true)).map_err(err),
                                                );
                                            });
                                            Ok(())
                                        },
                                    )),
                                )
                                .map_err(err)
                        }
                    };
                    if let Err(e) = run() {
                        a.reply(tag, id, Err(e));
                    }
                });
                return;
            }
            "settings.import" | "settings.export" | "downloads.choose" => {
                let prefs = self.settings.clone();
                self.worker(
                    move || match method.as_str() {
                        "downloads.choose" => Ok(json!(rfd::FileDialog::new().pick_folder())),
                        "settings.export" => {
                            if let Some(path) = rfd::FileDialog::new()
                                .set_file_name("Tuff Settings.json")
                                .save_file()
                            {
                                storage::save(&path, &prefs).map_err(err)?;
                            }
                            Ok(Value::Null)
                        }
                        _ => {
                            let Some(file) = rfd::FileDialog::new()
                                .add_filter("Settings", &["json"])
                                .pick_file()
                            else {
                                return Ok(Value::Null);
                            };
                            let parsed: Value =
                                serde_json::from_slice(&std::fs::read(file).map_err(err)?)
                                    .map_err(err)?;
                            if !parsed["theme"].is_object() {
                                return Err("This is not a Tuff settings file.".into());
                            }
                            let mut merged = prefs;
                            for (group, values) in parsed.as_object().unwrap() {
                                if group != "windowsShortcuts"
                                    && let (Some(mine), Some(changes)) =
                                        (merged[group].as_object_mut(), values.as_object())
                                {
                                    mine.extend(changes.clone());
                                } else {
                                    merged[group] = values.clone();
                                }
                            }
                            Ok(settings::normalize(merged))
                        }
                    },
                    move |a, r| {
                        if let Ok(s) = &r
                            && s.is_object()
                        {
                            a.configure(s.clone());
                        }
                        a.reply(tag, id, r);
                    },
                );
                return;
            }
            "backup.restart" | "updates.restart" => {
                self.close_request(k, &method, "", false);
                Ok(Value::Null)
            }
            "backup.create" | "backup.open" | "backup.restore" | "backup.status"
            | "backup.schedule" | "import.sources" | "import.summary" | "import.run"
            | "import.pick" => {
                if method == "backup.create" {
                    self.save();
                    p["settings"] = self.settings.clone();
                    if list(&p["items"]).contains(&json!("cookies")) {
                        let profiles = list(&self.windows[&k].browser.ui()["profiles"]).to_vec();
                        p["cookies"] = json!([]);
                        self.backup_cookies(tag, id, profiles, p);
                        return;
                    }
                }
                self.backup_service(tag, id, method, p);
                return;
            }
            "sync.status"
            | "sync.signIn"
            | "sync.signOut"
            | "sync.now"
            | "sync.setKind"
            | "sync.setOpenTabs"
            | "sync.setProfile"
            | "bookmarks.isShared"
            | "bookmarks.setShared"
            | "search.engines"
            | "search.validTemplate"
            | "bangs.custom"
            | "bangs.save"
            | "bangs.remove"
            | "bangs.find"
            | "bangs.update"
            | "bangs.status"
            | "contacts.list"
            | "contacts.save"
            | "contacts.remove"
            | "cards.list"
            | "cards.remove"
            | "passwords.list"
            | "passwords.health"
            | "passwords.removeNever" => {
                let core = self.core.client.clone();
                if method == "bookmarks.setShared" {
                    p["profiles"] = Value::Array(
                        list(&self.windows[&k].browser.ui()["profiles"])
                            .iter()
                            .map(|p| p["id"].clone())
                            .collect(),
                    );
                }
                self.worker(
                    move || core.ask(&method, p),
                    move |a, r| a.reply(tag, id, r),
                );
                return;
            }
            "webApps.uninstall" => {
                let data = self.storage.data.clone();
                self.worker(
                    move || shell::service(&data, &method, &p),
                    move |a, result| match result {
                        Ok(record) => a.remove_app_profile(tag, id, &record),
                        Err(e) => a.reply(tag, id, Err(e)),
                    },
                );
                return;
            }
            "links.list"
            | "links.save"
            | "links.match"
            | "links.remove"
            | "links.move"
            | "links.apps"
            | "webApps.list"
            | "webApps.open"
            | "webApps.reveal"
            | "defaultBrowser"
            | "defaultBrowser.status"
            | "settings.folder"
            | "settings.log"
            | "updates.status"
            | "updates.set"
            | "updates.check"
            | "updates.cancel"
            | "updates.download"
            | "updates.skip"
            | "updates.later" => {
                let data = self.storage.data.clone();
                self.worker(
                    move || shell::service(&data, &method, &p),
                    move |a, r| a.reply(tag, id, r),
                );
                return;
            }
            _ => Err(format!("Unsupported setting: {method}")),
        };
        self.reply(tag, id, r);
    }
    fn remove_app_profile(&mut self, tag: Tag, id: Value, record: &Value) {
        // Only the verified install record can identify the app's dedicated store.
        // A profile imported from a backup must never be removed by this action.
        let Ok(uuid) = uuid::Uuid::parse_str(text(&record["deleteProfile"])) else {
            return self.reply(tag, id, Err("Invalid app profile.".into()));
        };
        let profile = uuid.to_string().to_ascii_uppercase();
        let in_use = self
            .windows
            .values()
            .filter(|w| w.app.is_none())
            .map(|w| &w.browser)
            .chain(self.parked.iter())
            .any(|b| {
                list(&b.ui()["profiles"])
                    .iter()
                    .any(|p| uuid::Uuid::parse_str(text(&p["id"])) == Ok(uuid))
            });
        if in_use {
            return self.reply(
                tag,
                id,
                Err("The app was removed. A browser profile still uses its site data.".into()),
            );
        }
        if let Some((&k, _)) = self
            .windows
            .iter()
            .find(|(_, w)| w.app.as_ref().is_some_and(|app| app["id"] == record["id"]))
        {
            self.close_window(k);
        }
        self.extensions.forget_app(&profile);
        let owner = if self.windows.contains_key(&tag.window) {
            tag.window
        } else {
            self.active
        };
        self.profile_view(owner, &profile, move |a, result| {
            let removed = result.and_then(|ctrl| unsafe {
                let deleted = ctrl
                    .CoreWebView2()
                    .and_then(|web| web.cast::<ICoreWebView2_13>())
                    .and_then(|web| web.Profile())
                    .and_then(|profile| profile.cast::<ICoreWebView2Profile8>())
                    .and_then(|profile| profile.Delete());
                let _ = ctrl.Close();
                deleted.map(|_| json!(true)).map_err(|e| {
                    format!("The app was removed, but Windows couldn't remove its site data. {e}")
                })
            });
            a.reply(tag, id, removed);
        });
    }

    // A settings document uses a separate, empty profile. For site data work
    // get a hidden, unnavigated controller on the user's actual profile.
    fn profile_view(
        &mut self,
        k: usize,
        profile: &str,
        done: impl FnOnce(&mut App, Result<ICoreWebView2Controller, String>) + 'static,
    ) {
        let Some(w) = self.windows.get(&k) else {
            return;
        };
        let complete = Rc::new(RefCell::new(Some(done)));
        let notify = complete.clone();
        let start = || -> windows::core::Result<()> {
            unsafe {
                let options = self.env.CreateCoreWebView2ControllerOptions()?;
                options.SetProfileName(&HSTRING::from(profile_name(profile)))?;
                self.env.CreateCoreWebView2ControllerWithOptions(
                    w.hwnd,
                    &options,
                    &CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
                        move |status, ctrl| {
                            let result = status.map_err(err).and_then(|_| {
                                ctrl.ok_or_else(|| "Couldn’t open the profile.".to_string())
                            });
                            if let Ok(c) = &result {
                                let _ = c.SetIsVisible(false);
                            }
                            defer(move |a| {
                                if let Some(f) = notify.borrow_mut().take() {
                                    f(a, result);
                                }
                            });
                            Ok(())
                        },
                    )),
                )
            }
        };
        if let Err(e) = start()
            && let Some(f) = complete.borrow_mut().take()
        {
            f(self, Err(err(e)));
        }
    }
    pub(super) fn restore_profiles(&mut self, mut pending: Value) {
        if let Some(entries) = pending["extensions"].as_array() {
            // Only offer store entries. Never load an unpacked path from a backup.
            for e in entries {
                let id = text(&e["id"]);
                let slug = text(&e["storeId"]);
                let url = match text(&e["source"]) {
                    "firefox"
                        if !slug.is_empty()
                            && slug
                                .bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)) =>
                    {
                        format!("https://addons.mozilla.org/firefox/addon/{slug}/")
                    }
                    source @ ("edge" | "chrome")
                        if id.len() == 32 && id.bytes().all(|b| (b'a'..=b'p').contains(&b)) =>
                    {
                        if source == "edge" {
                            format!("https://microsoftedge.microsoft.com/addons/detail/{id}")
                        } else {
                            format!("https://chromewebstore.google.com/detail/{id}")
                        }
                    }
                    _ => continue,
                };
                self.restore_extensions
                    .push(json!({"name":e["name"], "id":id, "url":url, "storeId":slug}));
            }
            if self.restore_extensions.is_empty() {
                self.ack_restore("extensions");
            } else {
                self.toast(
                    self.active,
                    "Review your backed-up extensions in Settings → Extensions.",
                );
            }
        }
        if let Some(sets) = pending.get_mut("cookies").and_then(Value::as_array_mut) {
            self.restoring_cookies = true;
            self.restore_cookies(std::mem::take(sets));
        }
    }

    fn ack_restore(&mut self, key: &str) -> bool {
        match backup::service(
            &self.storage.data,
            &self.core.client,
            "backup.ack",
            &json!({(key):true}),
        ) {
            Ok(_) => true,
            Err(e) => {
                self.storage.log(&e);
                self.toast(self.active, "Couldn’t finish restoring the backup.");
                false
            }
        }
    }

    fn restore_cookies(&mut self, mut sets: Vec<Value>) {
        let Some(set) = sets.pop() else {
            self.ack_restore("cookies");
            self.finish_cookies(Ok(()));
            return;
        };
        let profile = text(&set["profile"]).to_owned();
        if uuid::Uuid::parse_str(&profile).is_err() {
            self.finish_cookies(Err("Invalid profile in the cookie backup.".into()));
            return;
        }
        self.profile_view(self.active, &profile, move |a, result| {
            let ctrl = match result {
                Ok(ctrl) => ctrl,
                Err(e) => return a.finish_cookies(Err(e)),
            };
            let result = unsafe { ctrl.CoreWebView2() }.map_err(err).and_then(|web| {
                backup::write_cookies(&web, &set["cookies"], true)?;
                Ok(web)
            });
            match result {
                Ok(web) => backup::read_cookies(&web, move |result| {
                    defer(move |a| {
                        unsafe {
                            let _ = ctrl.Close();
                        }
                        match result {
                            Ok(_) => a.restore_cookies(sets),
                            Err(e) => a.finish_cookies(Err(e)),
                        }
                    })
                }),
                Err(e) => {
                    unsafe {
                        let _ = ctrl.Close();
                    }
                    a.finish_cookies(Err(e));
                }
            }
        });
    }

    fn finish_cookies(&mut self, result: Result<(), String>) {
        self.restoring_cookies = false;
        for w in self.windows.values_mut() {
            w.dirty = true;
        }
        if let Err(e) = result {
            self.storage.log(&e);
            self.toast(
                self.active,
                "Couldn’t restore cookies. Tuff will try again at next launch.",
            );
        }
    }

    fn backup_cookies(&mut self, tag: Tag, id: Value, mut profiles: Vec<Value>, mut params: Value) {
        let Some(next) = profiles.pop() else {
            self.backup_service(tag, id, "backup.create".into(), params);
            return;
        };
        let profile = text(&next["id"]).to_owned();
        self.profile_view(tag.window, &profile.clone(), move |a, result| {
            let controller = match result {
                Ok(c) => c,
                Err(e) => {
                    a.reply(tag, id, Err(e));
                    return;
                }
            };
            match unsafe { controller.CoreWebView2() } {
                Ok(web) => backup::read_cookies(&web, move |answer| {
                    defer(move |a| {
                        unsafe {
                            let _ = controller.Close();
                        }
                        match answer {
                            Ok(cookies) => {
                                params["cookies"].as_array_mut().unwrap().push(
                                    json!({"profile":profile,"shared":false,"cookies":cookies}),
                                );
                                a.backup_cookies(tag, id, profiles, params);
                            }
                            Err(e) => a.reply(tag, id, Err(e)),
                        }
                    })
                }),
                Err(e) => a.reply(tag, id, Err(err(e))),
            }
        });
    }
    fn backup_service(&mut self, tag: Tag, id: Value, method: String, params: Value) {
        let data = self.storage.data.clone();
        let core = self.core.client.clone();
        let import = matches!(method.as_str(), "import.run" | "import.pick");
        self.worker(
            move || backup::service(&data, &core, &method, &params),
            move |a, result| {
                if !import {
                    a.reply(tag, id, result);
                    return;
                }
                let mut value = match result {
                    Ok(v) if v.is_object() => v,
                    other => {
                        a.reply(tag, id, other);
                        return;
                    }
                };
                let profile = text(&value["profile"]).to_owned();
                if let Some(w) = a.windows.get_mut(&tag.window)
                    && let Some(counts) = w.browser.import(&profile, &value)
                {
                    if let Some(map) = value["counts"].as_object_mut()
                        && let Some(tabs) = counts.as_object()
                    {
                        map.extend(tabs.clone());
                    }
                    w.dirty = true;
                    a.save_soon();
                }
                a.refresh_bookmarks();
                let cookies = value["cookies"].take();
                let mut summary = json!({"counts":value["counts"],"problems":value["problems"],"locked":value["locked"]});
                if list(&cookies).is_empty() {
                    a.reply(tag, id, Ok(summary));
                    return;
                }
                a.profile_view(tag.window, &profile, move |a, result| {
                    let controller = match result {
                        Ok(c) => c,
                        Err(e) => {
                            a.reply(tag, id, Err(e));
                            return;
                        }
                    };
                    match unsafe { controller.CoreWebView2() } {
                        Ok(web) => {
                            match backup::write_cookies(&web, &cookies, false) {
                                Ok(n) => summary["counts"]["cookies"] = json!(n),
                                Err(e) => {
                                    a.reply(tag, id, Err(e));
                                    unsafe {
                                        let _ = controller.Close();
                                    }
                                    return;
                                }
                            }
                            backup::read_cookies(&web, move |result| {
                                defer(move |a| {
                                    unsafe {
                                        let _ = controller.Close();
                                    }
                                    a.reply(tag, id, result.map(|_| summary));
                                })
                            });
                        }
                        Err(e) => a.reply(tag, id, Err(err(e))),
                    }
                });
            },
        );
    }
}
