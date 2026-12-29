//! All WebView2 controllers live on the window's STA. Callbacks enqueue their
//! work so a handler can close its own tab after WebView2 returns to the pump.
use super::*;
use webview2_com::*;
use windows::core::{BOOL, Interface, PCWSTR, PWSTR, Result as WinResult};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Chrome,
    Internal(&'static str),
    File,
    Site,
}

impl Kind {
    pub fn of(url: &str) -> Self {
        if let Some(name) = launch::internal(url) {
            Self::Internal(name)
        } else if viewer::handles(url) {
            Self::File
        } else {
            Self::Site
        }
    }
    fn trusted(self) -> bool {
        matches!(self, Self::Chrome | Self::Internal(_))
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct Tag {
    pub window: usize,
    pub serial: u64,
}
impl Tag {
    fn emit(self, event: Value) {
        defer(move |app| app.page_event(self, event))
    }
}

pub fn environment(
    storage: &Storage,
    settings: &Value,
) -> std::result::Result<ICoreWebView2Environment10, String> {
    let options = CoreWebView2EnvironmentOptions::default();
    let mut args = std::env::var("TUFF_BROWSER_ARGS").unwrap_or_default();
    if settings["privacy"]["autoplay"] == "allow" {
        args.push_str(" --autoplay-policy=no-user-gesture-required");
    }
    unsafe {
        options.set_are_browser_extensions_enabled(true);
        options.set_exclusive_user_data_folder_access(true);
        options.set_additional_browser_arguments(args);
    }
    let options: ICoreWebView2EnvironmentOptions = options.into();
    let (tx, rx) = mpsc::channel();
    let path = HSTRING::from(storage.data.join("Browser").as_os_str());
    unsafe {
        CreateCoreWebView2EnvironmentWithOptions(
            PCWSTR::null(),
            &path,
            &options,
            &CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |result, env| {
                let _ = tx.send(result.and_then(|_| {
                    env.ok_or_else(|| {
                        windows::core::Error::from(windows::Win32::Foundation::E_POINTER)
                    })
                }));
                Ok(())
            })),
        )
        .map_err(err)?;
        webview2_com::wait_with_pump(rx)
            .map_err(err)?
            .map_err(err)?
            .cast()
            .map_err(err)
    }
}

pub fn create(
    env: &ICoreWebView2Environment10,
    hwnd: HWND,
    profile: &str,
    private: bool,
    tag: Tag,
) -> WinResult<()> {
    unsafe {
        let options = env.CreateCoreWebView2ControllerOptions()?;
        options.SetProfileName(&HSTRING::from(profile))?;
        options.SetIsInPrivateModeEnabled(private)?;
        env.CreateCoreWebView2ControllerWithOptions(
            hwnd,
            &options,
            &CreateCoreWebView2ControllerCompletedHandler::create(Box::new(move |status, ctrl| {
                defer(move |app| app.created(tag, status, ctrl));
                Ok(())
            })),
        )
    }
}

pub struct View {
    pub tag: Tag,
    pub kind: Kind,
    pub profile: String,
    pub address: String,
    pub controller: ICoreWebView2Controller,
    pub web: ICoreWebView2,
    pub viewer: viewer::Viewer,
    pub start: Option<Instant>,
    pub bounds: Option<RECT>,
    searching: Option<String>,
    pub navigating: bool,
    pub navigation_id: Option<u64>,
    pub history_request: u64,
    pub muted: bool,
}

impl Drop for View {
    fn drop(&mut self) {
        unsafe {
            let _ = self.controller.Close();
        }
    }
}

pub(super) fn string(read: impl FnOnce(*mut PWSTR) -> WinResult<()>) -> WinResult<String> {
    let mut ptr = PWSTR::null();
    read(&mut ptr)?;
    Ok(take_pwstr(ptr))
}

/// Only replace new document requests that can safely be issued again as GETs.
/// A cancelled navigation also fires Completed, so match an upgrade by ID.
#[derive(Default)]
struct Navigation {
    latest: u64,
    upgrade: Option<(String, String, Option<u64>)>,
    allow_once: Option<String>,
}

fn apply_site(
    web: &ICoreWebView2,
    prefs: &Value,
    sites: &Sites,
    url: &str,
    private: bool,
) -> WinResult<()> {
    let advanced = &prefs["advanced"];
    let agent_kind = sites.get(url, "userAgent", private);
    let mode = agent_kind
        .as_deref()
        .unwrap_or(text(&advanced["userAgent"]));
    let custom = if agent_kind.is_some() {
        sites
            .get(url, "customUserAgent", private)
            .unwrap_or_default()
    } else {
        text(&advanced["customUserAgent"]).to_owned()
    };
    unsafe {
        let s = web.Settings()?;
        s.SetIsScriptEnabled(match sites.get(url, "javascript", private).as_deref() {
            Some("allow") => true,
            Some("block") => false,
            _ => prefs["privacy"]["javaScript"] != false,
        })?;
        let ua = s.cast::<ICoreWebView2Settings2>()?;
        let days = |year, month, day| {
            (chrono::Local::now().date_naive()
                - chrono::NaiveDate::from_ymd_opt(year, month, day).unwrap())
            .num_days()
            .max(0)
        };
        let firefox = 144 + days(2025, 10, 14) / 28;
        let chrome = 153 + days(2026, 9, 15) / 14;
        let agent = match mode {
            "chrome" => format!("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/{chrome}.0.0.0 Safari/537.36"),
            "firefox" => format!("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:{firefox}.0) Gecko/20100101 Firefox/{firefox}.0"),
            "macSafari" => "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15".into(),
            "custom" => custom.trim().to_owned(),
            _ => String::new(),
        };
        ua.SetUserAgent(&HSTRING::from(agent))?;
    }
    Ok(())
}

fn navigation(
    web: &ICoreWebView2,
    tag: Tag,
    prefs: Rc<RefCell<Value>>,
    sites: Sites,
    private: bool,
    tracking: Rc<RefCell<links::Tracking>>,
    installed: Option<Value>,
) -> WinResult<()> {
    let state = Rc::new(RefCell::new(Navigation::default()));
    let (nav, settings) = (state.clone(), prefs.clone());
    let mut token = 0;
    unsafe {
        web.add_NavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |web, args| {
                let (Some(web), Some(args)) = (web, args) else {
                    return Ok(());
                };
                let url = string(|p| args.Uri(p))?;
                if let Some(app) = &installed
                    && !shell::web_app_keeps(app, &url)
                {
                    let mut gesture = BOOL::default();
                    args.IsUserInitiated(&mut gesture)?;
                    if gesture.as_bool() {
                        args.SetCancel(true)?;
                        tag.emit(json!({"event":"popup","url":url}));
                        return Ok(());
                    }
                }
                let mut id = 0;
                args.NavigationId(&mut id)?;
                let mut state = nav.borrow_mut();
                state.latest = id;
                if url.to_ascii_lowercase().starts_with("tuff:") {
                    return args.SetCancel(true);
                }
                if url.to_ascii_lowercase().starts_with("magnet:") {
                    args.SetCancel(true)?;
                    tag.emit(json!({"event":"magnet","url":url}));
                    return Ok(());
                }
                let prefs = settings.borrow();
                let mut redirected = BOOL::default();
                args.IsRedirected(&mut redirected)?;
                let mut kind = COREWEBVIEW2_NAVIGATION_KIND::default();
                let new_doc = args
                    .cast::<ICoreWebView2NavigationStartingEventArgs3>()
                    .and_then(|a| a.NavigationKind(&mut kind))
                    .is_ok()
                    && kind == COREWEBVIEW2_NAVIGATION_KIND_NEW_DOCUMENT;
                if !redirected.as_bool() {
                    let skip = state.allow_once.take().as_ref() == Some(&url);
                    if let Some((_, target, active)) = &mut state.upgrade
                        && *target == url
                        && active.is_none()
                    {
                        *active = Some(id);
                    } else {
                        state.upgrade = None;
                        let mut body = BOOL::default();
                        if new_doc
                            && !skip
                            && is_web(&url)
                            && args
                                .RequestHeaders()
                                .and_then(|h| {
                                    h.Contains(windows::core::w!("Content-Type"), &mut body)
                                })
                                .is_ok()
                            && !body.as_bool()
                        {
                            let mut gesture = BOOL::default();
                            args.IsUserInitiated(&mut gesture)?;
                            let clean = if gesture.as_bool()
                                && prefs["mods"]["stripTrackingParams"] == true
                            {
                                tracking.borrow().clean(&url)
                            } else {
                                None
                            };
                            let from = clean.as_deref().unwrap_or(&url);
                            let secure = if prefs["privacy"]["upgradeToHTTPS"] == true
                                || prefs["privacy"]["httpsOnly"] == true
                            {
                                links::upgrade(from)
                            } else {
                                None
                            };
                            if let Some(target) = &secure {
                                state.upgrade = Some((from.into(), target.clone(), None));
                            }
                            if let Some(target) = secure.or(clean) {
                                args.SetCancel(true)?;
                                let nav = nav.clone();
                                defer(move |a| {
                                    if nav.borrow().latest == id
                                        && let Some(v) = a.view(tag)
                                    {
                                        let _ = v.web.Navigate(&HSTRING::from(target));
                                    }
                                });
                                return Ok(());
                            }
                        }
                    }
                } else {
                    state.upgrade = None;
                }
                drop(state);
                tag.emit(json!({"event":"starting","navigation":id}));
                apply_site(&web, &prefs, &sites, &url, private)
            })),
            &mut token,
        )?;
        web.add_NavigationCompleted(
            &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                let Some(args) = args else { return Ok(()) };
                let mut id = 0;
                args.NavigationId(&mut id)?;
                let mut nav = state.borrow_mut();
                if nav.latest != id || !matches!(&nav.upgrade,Some((_,_,Some(active))) if *active==id) {
                    return Ok(());
                }
                let (url, _, _) = nav.upgrade.take().unwrap();
                let mut status = COREWEBVIEW2_WEB_ERROR_STATUS::default();
                args.WebErrorStatus(&mut status)?;
                // Never turn a certificate failure into a silent HTTP downgrade.
                if !matches!(
                    status,
                    COREWEBVIEW2_WEB_ERROR_STATUS_CANNOT_CONNECT | COREWEBVIEW2_WEB_ERROR_STATUS_CONNECTION_RESET | COREWEBVIEW2_WEB_ERROR_STATUS_ERROR_HTTP_INVALID_SERVER_RESPONSE | COREWEBVIEW2_WEB_ERROR_STATUS_SERVER_UNREACHABLE | COREWEBVIEW2_WEB_ERROR_STATUS_TIMEOUT
                ) {
                    return Ok(());
                }
                let state = state.clone();
                let strict = prefs.borrow()["privacy"]["httpsOnly"] == true;
                defer(move |a| {
                    if a.view(tag).is_none() || state.borrow().latest != id {
                        return;
                    }
                    let host = url::Url::parse(&url).ok().and_then(|u| u.host_str().map(str::to_owned)).unwrap_or_default();
                    let resume = move |a: &mut App, ok: bool, _: Vec<String>| {
                        if ok
                            && state.borrow().latest == id
                            && let Some(v) = a.view(tag)
                        {
                            state.borrow_mut().allow_once = Some(url.clone());
                            let _ = v.web.Navigate(&HSTRING::from(url));
                        }
                    };
                    if strict {
                        a.prompt(
                            tag.window,
                            json!({"title":format!("Couldn’t connect securely to {host}"),"message":"Over HTTP, someone on your network could see or change what you send. Continue to this site once?","destructive":true,"confirm":"Continue"}),
                            resume,
                        );
                    } else {
                        resume(a, true, vec![]);
                    }
                });
                Ok(())
            })),
            &mut token,
        )?;
    }
    Ok(())
}

impl View {
    pub fn new(
        tag: Tag,
        kind: Kind,
        controller: ICoreWebView2Controller,
        profile: String,
        address: String,
        app: &App,
    ) -> WinResult<Self> {
        let web = unsafe { controller.CoreWebView2()? };
        let mut viewer = viewer::Viewer::new(app.core.client.clone());
        viewer.set_data_dir(&app.storage.data);
        viewer.on_link(move |url| tag.emit(json!({"event":"popup","url":url})));
        let view = Self {
            tag,
            kind,
            controller,
            web,
            profile,
            address,
            viewer,
            start: None,
            bounds: None,
            searching: None,
            navigating: false,
            navigation_id: None,
            history_request: 0,
            muted: false,
        };
        unsafe {
            view.controller.SetIsVisible(false)?;
        }
        if kind == Kind::Site {
            menu::attach(&view.web, tag, app.prefs.clone())?;
            navigation(
                &view.web,
                tag,
                app.prefs.clone(),
                app.sites.clone(),
                app.windows[&tag.window].private,
                app.tracking.clone(),
                app.windows[&tag.window].app.clone(),
            )?;
        }
        view.listen(app.prefs.clone())?;
        view.configure(&app.settings)?;
        Ok(view)
    }

    pub fn configure(&self, prefs: &Value) -> WinResult<()> {
        let external = self.kind == Kind::Site;
        let advanced = &prefs["advanced"];
        unsafe {
            let s = self.web.Settings()?;
            s.SetAreHostObjectsAllowed(false)?;
            s.SetIsWebMessageEnabled(!external)?;
            s.SetIsStatusBarEnabled(false)?;
            s.SetAreDevToolsEnabled(external && advanced["webInspector"] == true)?;
            s.SetIsScriptEnabled(!external || prefs["privacy"]["javaScript"] != false)?;
            s.SetAreDefaultContextMenusEnabled(!self.kind.trusted())?;
            s.SetIsZoomControlEnabled(self.kind != Kind::Chrome)?;
            s.cast::<ICoreWebView2Settings3>()?
                .SetAreBrowserAcceleratorKeysEnabled(false)?;
            let fill = s.cast::<ICoreWebView2Settings4>()?;
            fill.SetIsPasswordAutosaveEnabled(false)?;
            fill.SetIsGeneralAutofillEnabled(false)?;
            if let Ok(s) = s.cast::<ICoreWebView2Settings6>() {
                s.SetIsSwipeNavigationEnabled(external && advanced["swipeNavigation"] == true)?;
            }
            if let Ok(s) = s.cast::<ICoreWebView2Settings8>() {
                let _ =
                    s.SetIsReputationCheckingRequired(prefs["privacy"]["fraudWarnings"] != false);
            }
            if external {
                let profile = self.web.cast::<ICoreWebView2_13>()?.Profile()?;
                profile.SetPreferredColorScheme(match text(&prefs["theme"]["pageAppearance"]) {
                    "light" => COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT,
                    "dark" => COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK,
                    _ => COREWEBVIEW2_PREFERRED_COLOR_SCHEME_AUTO,
                })?;
            }
        }
        Ok(())
    }

    fn listen(&self, preferences: Rc<RefCell<Value>>) -> WinResult<()> {
        let tag = self.tag;
        let kind = self.kind;
        let web = &self.web;
        let mut token = 0;
        unsafe {
            self.controller.add_AcceleratorKeyPressed(
                &AcceleratorKeyPressedEventHandler::create(Box::new(move |_, args| {
                    let Some(args) = args else { return Ok(()) };
                    let mut state = COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN;
                    args.KeyEventKind(&mut state)?;
                    if state != COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN
                        && state != COREWEBVIEW2_KEY_EVENT_KIND_SYSTEM_KEY_DOWN
                    {
                        return Ok(());
                    }
                    let mut key = 0;
                    args.VirtualKey(&mut key)?;
                    if let Some(keys) = native::keys(key)
                        && let Some(cmd) = settings::shortcut(&preferences.borrow(), &keys)
                    {
                        if kind == Kind::Internal("settings")
                            && !matches!(
                                cmd.as_str(),
                                "closeTab" | "closeWindow" | "newTab" | "openLocation"
                            )
                        {
                            return Ok(());
                        }
                        args.SetHandled(true)?;
                        tag.emit(json!({"event":"command","cmd":cmd}));
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            self.controller.add_GotFocus(
                &FocusChangedEventHandler::create(Box::new(move |_, _| {
                    tag.emit(json!({"event":"focus"}));
                    Ok(())
                })),
                &mut token,
            )?;
            web.add_ProcessFailed(
                &ProcessFailedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut failure = COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED;
                        args.ProcessFailedKind(&mut failure)?;
                        if matches!(
                            failure,
                            COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                                | COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED
                        ) {
                            tag.emit(json!({"event":"lost"}));
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            if kind.trusted() {
                // A trusted view is loaded once with NavigateToString. Never
                // reuse it to display a link, even if it looks like a Tuff URL.
                let first = std::cell::Cell::new(true);
                web.add_NavigationStarting(
                    &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                        if let Some(args) = args {
                            let url = string(|p| args.Uri(p))?;
                            // Some runtimes report the initial HTML transport as a data URI.
                            let initial_html =
                                first.replace(false) && url.starts_with("data:text/html");
                            if !initial_html && url.split('#').next() != Some("about:blank") {
                                args.SetCancel(true)?;
                                if is_web(&url) {
                                    tag.emit(json!({"event":"popup","url":url}));
                                }
                            }
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
                web.add_WebMessageReceived(
                    &WebMessageReceivedEventHandler::create(Box::new(move |_, args| {
                        if let Some(args) = args
                            && string(|p| args.Source(p))?.split('#').next() == Some("about:blank")
                            && let Ok(message) = serde_json::from_str::<Value>(&string(|p| {
                                args.WebMessageAsJson(p)
                            })?)
                            && message.is_object()
                        {
                            tag.emit(json!({"event":"message","data":message}));
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
            }
            if kind != Kind::File {
                web.add_NewWindowRequested(
                    &NewWindowRequestedEventHandler::create(Box::new(move |_, args| {
                        if let Some(args) = args {
                            args.SetHandled(true)?;
                            let mut gesture = BOOL::default();
                            args.IsUserInitiated(&mut gesture)?;
                            let url = string(|p| args.Uri(p))?;
                            if is_web(&url) {
                                let down = |key| {
                                    windows::Win32::UI::Input::KeyboardAndMouse::GetKeyState(key)
                                        < 0
                                };
                                tag.emit(
                                    json!({"event":"popup","url":url,"automatic":!gesture.as_bool(),
                                    "ctrl":gesture.as_bool() && down(17),"shift":down(16)}),
                                );
                            }
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
            }
            if kind == Kind::Chrome {
                return Ok(());
            }
            if kind == Kind::Site {
                web.add_HistoryChanged(
                    &HistoryChangedEventHandler::create(Box::new(move |_, _| {
                        tag.emit(json!({"event":"historyChanged"}));
                        Ok(())
                    })),
                    &mut token,
                )?;
                web.add_SourceChanged(
                    &SourceChangedEventHandler::create(Box::new(move |sender, args| {
                        if let Some(web) = sender {
                            let url = string(|p| web.Source(p))?;
                            let mut new_document = BOOL::default();
                            if let Some(args) = args {
                                args.IsNewDocument(&mut new_document)?;
                            }
                            tag.emit(json!({"event":"source","url":url,"newDocument":new_document.as_bool()}));
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
                web.cast::<ICoreWebView2_8>()?
                    .add_IsDocumentPlayingAudioChanged(
                        &IsDocumentPlayingAudioChangedEventHandler::create(Box::new(
                            move |sender, _| {
                                if let Some(web) = sender {
                                    let mut playing = BOOL::default();
                                    web.cast::<ICoreWebView2_8>()?
                                        .IsDocumentPlayingAudio(&mut playing)?;
                                    tag.emit(json!({"event":"audio","playing":playing.as_bool()}));
                                }
                                Ok(())
                            },
                        )),
                        &mut token,
                    )?;
            }
            web.add_DocumentTitleChanged(
                &DocumentTitleChangedEventHandler::create(Box::new(move |sender, _| {
                    if let Some(web) = sender {
                        let title = string(|p| web.DocumentTitle(p))?;
                        tag.emit(json!({"event":"title","title":title}));
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            web.add_NavigationCompleted(
                &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut ok = BOOL::default();
                        args.IsSuccess(&mut ok)?;
                        let mut id = 0;
                        args.NavigationId(&mut id)?;
                        tag.emit(json!({"event":"loaded","success":ok.as_bool(),"navigation":id}));
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        Ok(())
    }
    pub fn move_to(&mut self, rect: Option<RECT>) {
        if self.bounds == rect {
            return;
        }
        unsafe {
            if let Some(r) = rect {
                let _ = self.controller.SetBounds(r);
            }
            if self.bounds.is_some() != rect.is_some() {
                let _ = self.controller.SetIsVisible(rect.is_some());
            }
        }
        self.bounds = rect;
    }
    pub fn mute(&mut self, mute: bool) {
        if self.kind == Kind::Site
            && self.muted != mute
            && let Ok(audio) = self.web.cast::<ICoreWebView2_8>()
        {
            self.muted = mute;
            unsafe {
                let _ = audio.SetIsMuted(mute);
            }
        }
    }
    pub fn focus(&self) {
        unsafe {
            let _ = self
                .controller
                .MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
        }
    }
    pub fn post(&self, data: Value) {
        unsafe {
            let _ = self
                .web
                .PostWebMessageAsJson(&HSTRING::from(data.to_string()));
        }
    }
    pub fn js(&self, script: &str) {
        unsafe {
            let _ = self.web.ExecuteScript(&HSTRING::from(script), None);
        }
    }
    pub fn html(&self, html: String) -> WinResult<()> {
        unsafe { self.web.NavigateToString(&HSTRING::from(html)) }
    }
    pub fn navigate(&mut self) -> WinResult<()> {
        self.start = None;
        unsafe {
            self.web.Navigate(&HSTRING::from(&self.address))?;
        }
        self.navigation_id = None;
        self.navigating = true;
        Ok(())
    }
    pub fn traverse(&mut self, back: bool, entry: Option<i64>) -> bool {
        if self.kind != Kind::Site {
            return false;
        }
        let result = unsafe {
            if self.can_go(back) {
                if back {
                    self.web.GoBack()
                } else {
                    self.web.GoForward()
                }
            } else if let Some(entry) = entry {
                // Reopening this URL with Navigate would discard Forward.
                let tag = self.tag;
                self.web.CallDevToolsProtocolMethod(
                    windows::core::w!("Page.navigateToHistoryEntry"),
                    &HSTRING::from(json!({"entryId":entry}).to_string()),
                    &CallDevToolsProtocolMethodCompletedHandler::create(Box::new(
                        move |status, _| {
                            if status.is_err() {
                                tag.emit(json!({"event":"historyFailed"}));
                            }
                            Ok(())
                        },
                    )),
                )
            } else {
                return false;
            }
        };
        if result.is_ok() {
            self.navigation_id = None;
            self.navigating = true;
        }
        result.is_ok()
    }
    pub fn can_go(&self, back: bool) -> bool {
        let mut enabled = BOOL::default();
        unsafe {
            let _ = if back {
                self.web.CanGoBack(&mut enabled)
            } else {
                self.web.CanGoForward(&mut enabled)
            };
        }
        enabled.as_bool()
    }
    pub fn find_count(&self) -> WinResult<Option<Value>> {
        let Some(term) = self.searching.as_ref().filter(|s| !s.is_empty()) else {
            return Ok(None);
        };
        unsafe {
            let find = self.web.cast::<ICoreWebView2_28>()?.Find()?;
            let (mut total, mut current) = (0, 0);
            find.MatchCount(&mut total)?;
            find.ActiveMatchIndex(&mut current)?;
            Ok(Some(
                json!({"cmd":"findCount","text":term,"total":total,"current":current+1}),
            ))
        }
    }

    pub fn find(&mut self, term: &str, previous: bool) -> WinResult<()> {
        unsafe {
            let find = self.web.cast::<ICoreWebView2_28>()?.Find()?;
            if term.is_empty() {
                if let Some(search) = &mut self.searching {
                    search.clear();
                    return find.Stop();
                }
                return Ok(());
            }
            if self.searching.as_deref() == Some(term) {
                return if previous {
                    find.FindPrevious()
                } else {
                    find.FindNext()
                };
            }
            let tag = self.tag;
            if self.searching.is_none() {
                // Start completes once. Moving between matches and changes
                // to the document report their results through these events.
                find.add_ActiveMatchIndexChanged(
                    &FindActiveMatchIndexChangedEventHandler::create(Box::new(move |_, _| {
                        tag.emit(json!({"event":"find"}));
                        Ok(())
                    })),
                    &mut 0,
                )?;
                find.add_MatchCountChanged(
                    &FindMatchCountChangedEventHandler::create(Box::new(move |_, _| {
                        tag.emit(json!({"event":"find"}));
                        Ok(())
                    })),
                    &mut 0,
                )?;
                self.searching = Some(String::new());
            }
            let options = self
                .web
                .cast::<ICoreWebView2_2>()?
                .Environment()?
                .cast::<ICoreWebView2Environment15>()?
                .CreateFindOptions()?;
            options.SetFindTerm(&HSTRING::from(term))?;
            options.SetSuppressDefaultFindDialog(true)?;
            find.Start(
                &options,
                &FindStartCompletedHandler::create(Box::new(move |status| {
                    status?;
                    tag.emit(json!({"event":"find"}));
                    Ok(())
                })),
            )?;
            self.searching = Some(term.into());
            Ok(())
        }
    }
}
