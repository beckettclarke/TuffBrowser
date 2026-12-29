//! The controller releases event handlers on Close. Only the handlers keep
//! page state alive. The site manager keeps weak references for live updates.
use super::*;
use std::cell::Cell;
use webview2_com::{
    AddScriptToExecuteOnDocumentCreatedCompletedHandler,
    CallDevToolsProtocolMethodCompletedHandler, ContentLoadingEventHandler,
    DOMContentLoadedEventHandler, ExecuteScriptCompletedHandler,
    FrameChildFrameCreatedEventHandler, FrameCreatedEventHandler,
    FrameDOMContentLoadedEventHandler, FrameDestroyedEventHandler,
    FrameNavigationStartingEventHandler, LaunchingExternalUriSchemeEventHandler,
    Microsoft::Web::WebView2::Win32::*, PermissionRequestedEventHandler,
    ScriptDialogOpeningEventHandler, SourceChangedEventHandler, WebResourceRequestedEventHandler,
    take_pwstr,
};
use windows::core::{HSTRING, Interface, PWSTR, Result, w};

#[path = "dialogs.rs"]
mod dialogs;

type Reply = Box<dyn FnOnce(bool, Vec<String>)>;
type Prompt = dyn Fn(Value, Reply);

pub(super) struct Page {
    web: ICoreWebView2,
    private: bool,
    document: Cell<u64>,
    frames: RefCell<BTreeMap<usize, ICoreWebView2Frame2>>,
    dialogs: Cell<u32>,
    blocked: Cell<bool>,
    modded: Cell<bool>,
    images_blocked: Cell<bool>,
    muted_by_site: Cell<bool>,
    script: RefCell<String>,
    script_id: RefCell<Option<String>>,
    version: Cell<u64>,
}

fn text(get: impl FnOnce(*mut PWSTR) -> Result<()>) -> Result<String> {
    let mut value = PWSTR::null();
    get(&mut value)?;
    Ok(take_pwstr(value))
}

impl Sites {
    pub(super) fn each_page(&self, apply: impl Fn(Rc<Page>)) {
        let pages: Vec<_> = self
            .0
            .pages
            .borrow()
            .iter()
            .filter_map(|p| p.upgrade())
            .collect();
        for page in pages {
            apply(page);
        }
    }

    pub fn attach(
        &self,
        web: &ICoreWebView2,
        settings: &Value,
        private: bool,
        prompt: impl Fn(Value, Box<dyn FnOnce(bool, Vec<String>)>) + 'static,
    ) -> Result<()> {
        self.configure(settings);
        let page = Rc::new(Page {
            web: web.clone(),
            private,
            document: Cell::default(),
            frames: RefCell::default(),
            dialogs: Cell::default(),
            blocked: Cell::default(),
            modded: Cell::default(),
            script: RefCell::default(),
            images_blocked: Cell::default(),
            muted_by_site: Cell::default(),
            script_id: RefCell::default(),
            version: Cell::default(),
        });
        let prompt: Rc<Prompt> = Rc::new(prompt);
        let mut token = 0;
        unsafe {
            let options = web.Settings()?;
            options.SetAreDefaultScriptDialogsEnabled(false)?;
            options.SetAreHostObjectsAllowed(false)?;
            let options = options.cast::<ICoreWebView2Settings4>()?;
            options.SetIsPasswordAutosaveEnabled(false)?;
            options.SetIsGeneralAutofillEnabled(false)?;
            let (p, ask) = (page.clone(), prompt.clone());
            web.add_ScriptDialogOpening(
                &ScriptDialogOpeningEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        p.script_dialog(args, &*ask)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let (p, ask, sites) = (page.clone(), prompt.clone(), self.clone());
            web.add_PermissionRequested(
                &PermissionRequestedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        p.permission(args, &sites, &*ask)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let (p, sites) = (page.clone(), self.clone());
            web.cast::<ICoreWebView2_18>()?
                .add_LaunchingExternalUriScheme(
                    &LaunchingExternalUriSchemeEventHandler::create(Box::new(move |_, args| {
                        if let Some(args) = args {
                            p.open_app(args, &sites, &*prompt)?;
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
            let (p, sites) = (page.clone(), self.clone());
            web.add_SourceChanged(
                &SourceChangedEventHandler::create(Box::new(move |_, _| p.follow_site(&sites))),
                &mut token,
            )?;
            let p = page.clone();
            web.add_WebResourceRequested(
                &WebResourceRequestedEventHandler::create(Box::new(move |_, args| {
                    if p.images_blocked.get()
                        && let Some(args) = args
                    {
                        let mut kind = COREWEBVIEW2_WEB_RESOURCE_CONTEXT::default();
                        args.ResourceContext(&mut kind)?;
                        if kind == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_IMAGE {
                            let env = p.web.cast::<ICoreWebView2_2>()?.Environment()?;
                            let response = env.CreateWebResourceResponse(
                                None,
                                403,
                                w!("Blocked"),
                                w!("Cache-Control: no-store"),
                            )?;
                            args.SetResponse(&response)?;
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let (p, sites) = (page.clone(), self.clone());
            web.add_ContentLoading(
                &ContentLoadingEventHandler::create(Box::new(move |_, _| {
                    p.document.set(p.document.get().wrapping_add(1));
                    p.dialogs.set(0);
                    p.blocked.set(false);
                    p.modded.set(false);
                    p.apply(&sites, false, false)
                })),
                &mut token,
            )?;
            let (p, sites) = (page.clone(), self.clone());
            web.cast::<ICoreWebView2_2>()?.add_DOMContentLoaded(
                &DOMContentLoadedEventHandler::create(Box::new(move |_, _| {
                    p.apply(&sites, true, false)
                })),
                &mut token,
            )?;
            let sites = self.clone();
            let owner = Rc::downgrade(&page);
            web.cast::<ICoreWebView2_4>()?.add_FrameCreated(
                &FrameCreatedEventHandler::create(Box::new(move |_, args| {
                    if let (Some(args), Some(page)) = (args, owner.upgrade()) {
                        sites.frame(&page, &args.Frame()?)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
        }
        page.configure(self)?;
        let mut pages = self.0.pages.borrow_mut();
        pages.retain(|p| p.strong_count() > 0);
        pages.push(Rc::downgrade(&page));
        Ok(())
    }

    fn frame(&self, page: &Rc<Page>, frame: &ICoreWebView2Frame) -> Result<()> {
        let mut token = 0;
        let url = Rc::new(RefCell::new(String::new()));
        unsafe {
            let key = frame.as_raw() as usize;
            let owner = Rc::downgrade(page);
            frame.add_Destroyed(
                &FrameDestroyedEventHandler::create(Box::new(move |_, _| {
                    if let Some(page) = owner.upgrade() {
                        page.frames.borrow_mut().remove(&key);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            if let Ok(frame) = frame.cast::<ICoreWebView2Frame7>() {
                let sites = self.clone();
                let owner = Rc::downgrade(page);
                frame.add_FrameCreated(
                    &FrameChildFrameCreatedEventHandler::create(Box::new(move |_, args| {
                        if let (Some(args), Some(page)) = (args, owner.upgrade()) {
                            sites.frame(&page, &args.Frame()?)?;
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
            }
            let frame = frame.cast::<ICoreWebView2Frame2>()?;
            page.frames.borrow_mut().insert(key, frame.clone());
            let dest = url.clone();
            frame.add_NavigationStarting(
                &FrameNavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        dest.replace(text(|s| args.Uri(s))?);
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let sites = self.clone();
            frame.add_DOMContentLoaded(
                &FrameDOMContentLoadedEventHandler::create(Box::new(move |frame, _| {
                    if let Some(frame) = frame
                        && let Some(code) = sites.mod_script(&url.borrow(), true, false)
                    {
                        frame.cast::<ICoreWebView2Frame2>()?.ExecuteScript(
                            &HSTRING::from(code),
                            &ExecuteScriptCompletedHandler::create(Box::new(|_, _| Ok(()))),
                        )?;
                    }
                    Ok(())
                })),
                &mut token,
            )
        }
    }

    /// Only a boolean leaves each document. An error, a navigation or a slow
    /// frame keeps the tab open. Nothing runs while the user is typing.
    pub fn when_unedited(&self, web: &ICoreWebView2, ready: impl FnOnce() + 'static) {
        let Some(page) = self
            .0
            .pages
            .borrow()
            .iter()
            .filter_map(|p| p.upgrade())
            .find(|p| p.web == *web)
        else {
            return;
        };
        let document = page.document.get();
        let frames: Vec<_> = page.frames.borrow().values().cloned().collect();
        let remaining = Rc::new(Cell::new(frames.len() + 1));
        let ready = Rc::new(RefCell::new(Some(ready)));
        let start = std::time::Instant::now();
        let complete = || {
            let remaining = remaining.clone();
            let ready = ready.clone();
            let owner = Rc::downgrade(&page);
            ExecuteScriptCompletedHandler::create(Box::new(move |status, result| {
                if status.is_ok() && result == "true" {
                    remaining.set(remaining.get() - 1);
                    if remaining.get() == 0
                        && start.elapsed().as_secs() < 2
                        && let Some(page) = owner.upgrade()
                        && page.document.get() == document
                        && let Some(done) = ready.take()
                    {
                        done();
                    }
                }
                Ok(())
            }))
        };
        let check = HSTRING::from(include_str!("unedited.js"));
        unsafe {
            let _ = web.ExecuteScript(&check, &complete());
            for frame in frames {
                let _ = frame.ExecuteScript(&check, &complete());
            }
        }
    }
}

impl Page {
    fn follow_site(&self, sites: &Sites) -> Result<()> {
        unsafe {
            let url = text(|s| self.web.Source(s))?;
            let block = sites.decision(&url, "images", self.private) == Some(false);
            if self.images_blocked.get() != block {
                // Avoid intercepting requests at all on sites with normal image loading.
                let kind = COREWEBVIEW2_WEB_RESOURCE_CONTEXT_IMAGE;
                if let Ok(web) = self.web.cast::<ICoreWebView2_22>() {
                    let sources = COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_DOCUMENT;
                    if block {
                        web.AddWebResourceRequestedFilterWithRequestSourceKinds(
                            w!("*"),
                            kind,
                            sources,
                        )?;
                    } else {
                        web.RemoveWebResourceRequestedFilterWithRequestSourceKinds(
                            w!("*"),
                            kind,
                            sources,
                        )?;
                    }
                } else if block {
                    self.web.AddWebResourceRequestedFilter(w!("*"), kind)?;
                } else {
                    self.web.RemoveWebResourceRequestedFilter(w!("*"), kind)?;
                }
                self.images_blocked.set(block);
            }
            let mute = sites.decision(&url, "sound", self.private) == Some(false);
            if mute != self.muted_by_site.get() {
                let audio = self.web.cast::<ICoreWebView2_8>()?;
                let mut muted = windows::core::BOOL::default();
                audio.IsMuted(&mut muted)?;
                // A manually muted tab stays muted when it leaves this site.
                if !mute || !muted.as_bool() {
                    audio.SetIsMuted(mute)?;
                    self.muted_by_site.set(mute);
                }
            }
        }
        Ok(())
    }

    pub(super) fn configure(self: &Rc<Self>, sites: &Sites) -> Result<()> {
        let policy = sites.0.policy.get();
        unsafe {
            self.web
                .Settings()?
                .cast::<ICoreWebView2Settings8>()?
                .SetIsReputationCheckingRequired(policy.fraud_warnings)?;
            self.web
                .cast::<ICoreWebView2_13>()?
                .Profile()?
                .cast::<ICoreWebView2Profile3>()?
                .SetPreferredTrackingPreventionLevel(if policy.block_trackers {
                    COREWEBVIEW2_TRACKING_PREVENTION_LEVEL_BALANCED
                } else {
                    COREWEBVIEW2_TRACKING_PREVENTION_LEVEL_NONE
                })?;
            self.follow_site(sites)?;
            let script = sites.autoplay_script(self.private);
            if *self.script.borrow() == script {
                return Ok(());
            }
            let version = self.version.get().wrapping_add(1);
            self.version.set(version);
            if let Some(id) = self.script_id.take() {
                self.web
                    .RemoveScriptToExecuteOnDocumentCreated(&HSTRING::from(id))?;
            }
            self.script.take();
            if script.is_empty() {
                return Ok(());
            }
            let weak = Rc::downgrade(self);
            self.web.AddScriptToExecuteOnDocumentCreated(
                &HSTRING::from(&script),
                &AddScriptToExecuteOnDocumentCreatedCompletedHandler::create(Box::new(
                    move |result, id| {
                        if let Some(page) = weak.upgrade() {
                            if result.is_err() {
                                if page.version.get() == version {
                                    page.script.take();
                                }
                            } else if page.version.get() == version {
                                page.script_id.replace(Some(id));
                            } else {
                                page.web
                                    .RemoveScriptToExecuteOnDocumentCreated(&HSTRING::from(id))?;
                            }
                        }
                        Ok(())
                    },
                )),
            )?;
            self.script.replace(script);
        }
        Ok(())
    }

    // Construct the stylesheet in Tuff's own world, out of reach of the
    // page. Re-check the document after each asynchronous DevTools call.
    pub(super) fn apply(self: &Rc<Self>, sites: &Sites, ready: bool, edited: bool) -> Result<()> {
        if sites.0.mods.data.borrow().is_empty() && !self.modded.get() {
            return Ok(());
        }
        let url = unsafe { text(|s| self.web.Source(s))? };
        let Some(code) = sites.mod_script(&url, ready, edited && self.modded.get()) else {
            return Ok(());
        };
        self.modded.set(true);
        self.devtools("Page.getFrameTree", json!({}), move |page, tree| {
            let Some(frame) = tree["frameTree"]["frame"]["id"].as_str() else {
                return Ok(());
            };
            page.devtools(
                "Page.createIsolatedWorld",
                json!({"frameId":frame,"worldName":"tuff-mods"}),
                move |page, created| {
                    let Some(context) = created["executionContextId"].as_u64() else {
                        return Ok(());
                    };
                    page.devtools(
                        "Runtime.evaluate",
                        json!({"contextId":context,"expression":code}),
                        |_, _| Ok(()),
                    )
                },
            )
        })
    }

    fn devtools(
        self: &Rc<Self>,
        method: &str,
        params: Value,
        done: impl FnOnce(Rc<Page>, Value) -> Result<()> + 'static,
    ) -> Result<()> {
        let weak = Rc::downgrade(self);
        let document = self.document.get();
        unsafe {
            self.web.CallDevToolsProtocolMethod(
                &HSTRING::from(method),
                &HSTRING::from(params.to_string()),
                &CallDevToolsProtocolMethodCompletedHandler::create(Box::new(
                    move |status, data| {
                        if status.is_ok()
                            && let Some(p) = weak.upgrade()
                            && p.document.get() == document
                            && let Ok(value) = serde_json::from_str(&data)
                        {
                            done(p, value)?;
                        }
                        Ok(())
                    },
                )),
            )
        }
    }
}
