//! WebView2 callbacks and objects stay on the UI apartment. The existing host
//! timer polls pending operations, so attaching never spins a nested message loop.
use super::{
    Catalog, Result, SHIELD,
    blocker::{Blocker, FOLDER},
    package, write,
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs,
    future::{Future, poll_fn},
    path::{Path, PathBuf},
    pin::Pin,
    sync::mpsc::{self, Receiver, TryRecvError},
    task::{Context, Poll, Waker},
    time::{Duration, Instant},
};
use webview2_com::{
    BrowserExtensionEnableCompletedHandler, BrowserExtensionRemoveCompletedHandler,
    CreateCoreWebView2ControllerCompletedHandler, ExecuteScriptCompletedHandler,
    Microsoft::Web::WebView2::Win32::*, NavigationCompletedEventHandler,
    ProfileAddBrowserExtensionCompletedHandler, ProfileGetBrowserExtensionsCompletedHandler,
    WebMessageReceivedEventHandler, take_pwstr,
};
use windows::{
    Win32::UI::WindowsAndMessaging::HWND_MESSAGE,
    core::{self, BOOL, HSTRING, Interface, PWSTR},
};

type Extension = ICoreWebView2BrowserExtension;
type Job<T> = Pin<Box<dyn Future<Output = Result<T>>>>;

async fn wait<T>(rx: &Receiver<T>) -> Result<T> {
    let deadline = Instant::now() + Duration::from_secs(30);
    poll_fn(|_| match rx.try_recv() {
        Ok(value) => Poll::Ready(Ok(value)),
        Err(TryRecvError::Disconnected) => Poll::Ready(Err("WebView2 stopped.".into())),
        Err(_) if Instant::now() >= deadline => {
            Poll::Ready(Err("WebView2 took too long to respond.".into()))
        }
        Err(_) => Poll::Pending,
    })
    .await
}

fn string(get: impl FnOnce(*mut PWSTR) -> core::Result<()>) -> core::Result<String> {
    let mut text = PWSTR::null();
    get(&mut text)?;
    Ok(take_pwstr(text))
}

async fn loaded(profile: &ICoreWebView2Profile7) -> Result<HashMap<String, Extension>> {
    let (tx, rx) = mpsc::channel();
    let handler =
        ProfileGetBrowserExtensionsCompletedHandler::create(Box::new(move |status, list| {
            let _ = tx.send(status.map(|_| list));
            Ok(())
        }));
    unsafe {
        profile.GetBrowserExtensions(&handler)?;
    }
    let list = wait(&rx)
        .await??
        .ok_or("Missing WebView2 extension list.")?;
    let mut count = 0;
    let mut result = HashMap::new();
    unsafe {
        list.Count(&mut count)?;
        for n in 0..count {
            let extension = list.GetValueAtIndex(n)?;
            result.insert(string(|p| extension.Id(p))?, extension);
        }
    }
    Ok(result)
}

async fn add(profile: &ICoreWebView2Profile7, folder: &Path) -> Result<Extension> {
    let (tx, rx) = mpsc::channel();
    let handler =
        ProfileAddBrowserExtensionCompletedHandler::create(Box::new(move |status, extension| {
            let _ = tx.send(status.map(|_| extension));
            Ok(())
        }));
    unsafe {
        profile.AddBrowserExtension(&HSTRING::from(folder.as_os_str()), &handler)?;
    }
    wait(&rx)
        .await??
        .ok_or_else(|| "WebView2 didn’t load the extension.".into())
}

async fn enable(extension: &Extension, wanted: bool) -> Result<()> {
    let mut on = BOOL::default();
    unsafe {
        extension.IsEnabled(&mut on)?;
    }
    if on.as_bool() == wanted {
        return Ok(());
    }
    let (tx, rx) = mpsc::channel();
    let handler = BrowserExtensionEnableCompletedHandler::create(Box::new(move |status| {
        let _ = tx.send(status);
        Ok(())
    }));
    unsafe {
        extension.Enable(wanted, &handler)?;
    }
    wait(&rx).await??;
    Ok(())
}

async fn remove(extension: &Extension) -> Result<()> {
    let (tx, rx) = mpsc::channel();
    let handler = BrowserExtensionRemoveCompletedHandler::create(Box::new(move |status| {
        let _ = tx.send(status);
        Ok(())
    }));
    unsafe {
        extension.Remove(&handler)?;
    }
    wait(&rx).await??;
    Ok(())
}

#[derive(Clone)]
struct Browser {
    profile: ICoreWebView2Profile7,
    environment: ICoreWebView2Environment10,
    name: String,
    private: bool,
}

struct Hidden(ICoreWebView2Controller);
impl Drop for Hidden {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.Close();
        }
    }
}

impl Browser {
    async fn open(&self) -> Result<Hidden> {
        let (tx, rx) = mpsc::channel();
        let handler = CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
            move |status, controller| {
                let _ = tx.send(status.map(|_| controller.map(Hidden)));
                Ok(())
            },
        ));
        unsafe {
            let options = self.environment.CreateCoreWebView2ControllerOptions()?;
            options.SetProfileName(&HSTRING::from(&self.name))?;
            options.SetIsInPrivateModeEnabled(self.private)?;
            self.environment.CreateCoreWebView2ControllerWithOptions(
                HWND_MESSAGE,
                &options,
                &handler,
            )?;
        }
        let hidden = wait(&rx).await??.ok_or("Missing hidden controller.")?;
        unsafe {
            hidden.0.SetIsVisible(false)?;
        }
        Ok(hidden)
    }

    // The hidden controller never visits a site. Check the committed address
    // before passing it settings and accept answers only from that same page.
    async fn configure(&self, id: &str, options: &Value) -> Result<()> {
        let hidden = self.open().await?;
        let web = unsafe { hidden.0.CoreWebView2()? };
        let page = if id == SHIELD {
            "app.html"
        } else {
            "web_accessible_resources/noop.html"
        };
        let url = format!("chrome-extension://{id}/{page}");
        let (nav, loaded) = mpsc::channel();
        let navigation = NavigationCompletedEventHandler::create(Box::new(move |_, event| {
            if let Some(event) = event {
                let mut success = BOOL::default();
                unsafe {
                    event.IsSuccess(&mut success)?;
                }
                let _ = nav.send(success.as_bool());
            }
            Ok(())
        }));
        let (send, answers) = mpsc::channel();
        let expected = url.clone();
        let listener = WebMessageReceivedEventHandler::create(Box::new(move |_, event| {
            if let Some(event) = event
                && unsafe { string(|p| event.Source(p))? } == expected
            {
                let body = unsafe { string(|p| event.WebMessageAsJson(p))? };
                if let Ok(value) = serde_json::from_str::<Value>(&body)
                    && value["answer"].is_number()
                {
                    let _ = send.send(value);
                }
            }
            Ok(())
        }));
        let mut token = 0;
        unsafe {
            web.add_WebMessageReceived(&listener, &mut token)?;
            web.add_NavigationCompleted(&navigation, &mut token)?;
            web.Navigate(&HSTRING::from(&url))?;
        }
        if !wait(&loaded).await? || unsafe { string(|p| web.Source(p))? } != url {
            return Err("The built-in extension’s page didn’t open.".into());
        }
        if id == SHIELD {
            let gpc = options["gpc"] == true;
            let rules = if gpc {
                json!([{
                    "id":1,"priority":1,
                    "action":{"type":"modifyHeaders","requestHeaders":[{"header":"Sec-GPC","operation":"set","value":"1"}]},
                    "condition":{"urlFilter":"|http","resourceTypes":["main_frame","sub_frame","stylesheet","script","image",
                        "font","object","xmlhttprequest","ping","media","websocket","other"]}
                }])
            } else {
                json!([])
            };
            let names = if gpc { json!(["gpc"]) } else { json!([]) };
            for message in [
                json!({"id":1,"call":"rules","with":{"rules":rules}}),
                json!({"id":2,"call":"scripts","with":{"names":names}}),
                json!({"id":3,"call":"fonts","with":{"size":options["size"]}}),
            ] {
                unsafe {
                    web.PostWebMessageAsJson(&HSTRING::from(message.to_string()))?;
                }
            }
        } else {
            let script = format!(
                r#"({})({options}).then(
                () => chrome.webview.postMessage({{answer:1}}),
                e => chrome.webview.postMessage({{answer:1,error:String(e)}}));"#,
                include_str!("blocker.js")
            );
            let (tx, rx) = mpsc::channel();
            let handler = ExecuteScriptCompletedHandler::create(Box::new(move |status, _| {
                let _ = tx.send(status);
                Ok(())
            }));
            unsafe {
                web.ExecuteScript(&HSTRING::from(script), &handler)?;
            }
            wait(&rx).await??;
        }
        let mut pending = if id == SHIELD {
            HashSet::from([1, 2, 3])
        } else {
            HashSet::from([1])
        };
        while !pending.is_empty() {
            let answer = wait(&answers).await?;
            if let Some(error) = answer["error"].as_str() {
                return Err(error.to_owned().into());
            }
            let n = answer["answer"]
                .as_u64()
                .ok_or("Invalid extension response.")?;
            if !pending.remove(&n) {
                return Err("Unexpected extension response.".into());
            }
        }
        Ok(())
    }
}

struct Task {
    id: String,
    folder: PathBuf,
    enabled: bool,
    reload: bool,
    removed: bool,
    options: Option<Value>,
}

impl Task {
    async fn apply(self, browser: Browser, current: Option<Extension>) -> Result<()> {
        if self.removed || !self.enabled {
            if let Some(extension) = current {
                if self.removed {
                    if let Err(error) = remove(&extension).await {
                        // Even if Chromium can't delete it yet, stop its worker.
                        enable(&extension, false).await?;
                        return Err(error);
                    }
                } else {
                    enable(&extension, false).await?;
                }
            }
            return Ok(());
        }
        let extension = match current {
            Some(extension) if !self.reload => extension,
            previous => match add(&browser.profile, &self.folder).await {
                Ok(extension) => extension,
                Err(error) => {
                    // A failed reload mustn't leave an old, broader permission
                    // grant active after the user narrowed its manifest.
                    if self.options.is_none()
                        && let Some(old) = previous
                    {
                        enable(&old, false).await?;
                    }
                    return Err(error);
                }
            },
        };
        let actual = unsafe { string(|p| extension.Id(p))? };
        if self.id == FOLDER {
            // uBOL has no manifest key. Chromium derives its ID from the folder.
            let marker = self.folder.with_extension("id");
            if fs::read_to_string(&marker).ok().as_ref() != Some(&actual) {
                write(&marker, actual.as_bytes())?;
            }
        } else if actual != self.id {
            remove(&extension).await?;
            return Err("WebView2 returned an unexpected extension ID.".into());
        }
        enable(&extension, true).await?;
        if let Some(options) = self.options {
            browser.configure(&actual, &options).await?;
        }
        Ok(())
    }
}

#[derive(Default)]
struct Changes {
    first: bool,
    builtins: bool,
    users: HashMap<String, bool>,
}

impl Changes {
    fn pending(&self) -> bool {
        self.first || self.builtins || !self.users.is_empty()
    }

    fn tasks(
        mut self,
        catalog: &Catalog,
        blocker: &Blocker,
        profile: &str,
        private: bool,
    ) -> Vec<Task> {
        let mut tasks = Vec::new();
        if self.first || self.builtins {
            if blocker.shield {
                tasks.push(Task {
                    id: SHIELD.into(),
                    folder: catalog.root.join("Shield"),
                    enabled: true,
                    reload: self.first,
                    removed: false,
                    options: Some(blocker.rules.clone()),
                });
            }
            if blocker.version.is_some() {
                tasks.push(Task {
                    id: FOLDER.into(),
                    folder: catalog.root.join(FOLDER),
                    enabled: blocker.enabled(),
                    reload: self.first,
                    removed: false,
                    options: Some(blocker.options.clone()),
                });
            }
        }
        if self.first {
            for entry in &catalog.entries {
                self.users.insert(entry.id().into(), true);
            }
        }
        for (id, reload) in self.users {
            let entry = catalog.find(&id).ok();
            tasks.push(Task {
                folder: catalog.root.join(&id),
                id,
                reload,
                enabled: entry.is_some_and(|entry| entry.runs(profile, private)),
                removed: entry.is_none(),
                options: None,
            });
        }
        tasks
    }
}

type Errors = HashMap<String, String>;

async fn apply(browser: Browser, tasks: Vec<Task>, users: HashSet<String>) -> Result<Errors> {
    let mut current = loaded(&browser.profile).await?;
    let mut jobs: Vec<(String, Job<()>)> = Vec::new();
    for task in tasks {
        let installed = if task.id == FOLDER {
            let id = fs::read_to_string(task.folder.with_extension("id"))
                .ok()
                .filter(|s| package::valid_id(s) && !users.contains(s) && s != SHIELD);
            let known = id.and_then(|id| current.remove(&id));
            // The previous Windows host kept the same keyless folder but no ID.
            // A name may only identify a legacy copy to switch off. Never send
            // filter settings to an extension identified by its name.
            if known.is_none() && !task.enabled {
                current
                    .iter()
                    .find(|(id, ext)| {
                        !users.contains(*id)
                            && unsafe { string(|p| ext.Name(p)) }.is_ok_and(|n| {
                                n.starts_with("uBlock Origin Lite") || n.starts_with("uBO Lite")
                            })
                    })
                    .map(|(_, ext)| ext.clone())
            } else {
                known
            }
        } else {
            current.remove(&task.id)
        };
        jobs.push((
            task.id.clone(),
            Box::pin(task.apply(browser.clone(), installed)),
        ));
    }
    let mut errors = Errors::new();
    poll_fn(|cx| {
        jobs.retain_mut(|(id, future)| match future.as_mut().poll(cx) {
            Poll::Pending => true,
            Poll::Ready(result) => {
                if let Err(e) = result {
                    eprintln!("Couldn’t apply extension {id} in {}: {e}", browser.name);
                    errors.insert(id.clone(), e.to_string());
                }
                false
            }
        });
        if jobs.is_empty() {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
    Ok(errors)
}

struct Profile {
    browser: Browser,
    pid: u32,
    changes: Changes,
    batch: Option<Job<Errors>>,
    errors: Errors,
}

#[derive(Default)]
pub(super) struct Profiles(HashMap<(String, bool), Profile>);

impl Profiles {
    pub fn attach(
        &mut self,
        web: &ICoreWebView2,
        profile: &str,
        private: bool,
    ) -> core::Result<u32> {
        unsafe {
            let mut pid = 0;
            web.BrowserProcessId(&mut pid)?;
            let key = (profile.to_owned(), private);
            let environment: ICoreWebView2Environment10 =
                web.cast::<ICoreWebView2_2>()?.Environment()?.cast()?;
            let version = string(|p| environment.BrowserVersionString(p))?;
            let major = version
                .split('.')
                .next()
                .and_then(|s| s.parse().ok())
                .unwrap_or(140);
            if self.0.get(&key).is_some_and(|p| p.pid == pid) {
                return Ok(major);
            }
            let api: ICoreWebView2Profile7 = web.cast::<ICoreWebView2_13>()?.Profile()?.cast()?;
            let name = string(|p| api.ProfileName(p))?;
            let mut actual = BOOL::default();
            api.IsInPrivateModeEnabled(&mut actual)?;
            if private != actual.as_bool() || !name.eq_ignore_ascii_case(&profile.replace('-', ""))
            {
                return Err(windows::Win32::Foundation::E_INVALIDARG.into());
            }
            let browser = Browser {
                profile: api,
                environment,
                name,
                private,
            };
            self.0.insert(
                key,
                Profile {
                    browser,
                    pid,
                    changes: Changes {
                        first: true,
                        ..Default::default()
                    },
                    batch: None,
                    errors: Errors::new(),
                },
            );
            Ok(major)
        }
    }

    pub fn forget_app(&mut self, id: &str) {
        self.0.remove(&(id.to_owned(), false));
    }

    pub fn forget_private(&mut self) {
        self.0.retain(|(_, private), _| !*private);
    }

    pub fn ready(&self, profile: &str, private: bool) -> bool {
        self.0
            .get(&(profile.to_owned(), private))
            .is_none_or(|p| p.batch.is_none() && !p.changes.pending())
    }

    pub fn changed(&mut self, id: Option<&str>, reload: bool) {
        for profile in self.0.values_mut() {
            if let Some(id) = id {
                // Re-add on enable, including after a change made while off.
                profile
                    .changes
                    .users
                    .entry(id.into())
                    .and_modify(|r| *r |= reload)
                    .or_insert(reload);
            } else {
                profile.changes.builtins = true;
            }
        }
    }

    pub fn error(&self, id: &str) -> Option<&str> {
        self.0.values().find_map(|p| {
            p.errors
                .get(id)
                .or_else(|| p.errors.get("profile"))
                .map(String::as_str)
        })
    }

    pub fn tick(&mut self, catalog: &Catalog, blocker: &Blocker) {
        let mut cx = Context::from_waker(Waker::noop());
        for ((id, private), state) in &mut self.0 {
            if let Some(job) = &mut state.batch {
                match job.as_mut().poll(&mut cx) {
                    Poll::Pending => continue,
                    Poll::Ready(Ok(errors)) => state.errors.extend(errors),
                    Poll::Ready(Err(e)) => {
                        state.errors.insert("profile".into(), e.to_string());
                    }
                }
                state.batch = None;
            }
            if !state.changes.pending() {
                continue;
            }
            let tasks = std::mem::take(&mut state.changes).tasks(catalog, blocker, id, *private);
            state.errors.remove("profile");
            for task in &tasks {
                state.errors.remove(&task.id);
            }
            let users = catalog.entries.iter().map(|e| e.id().to_owned()).collect();
            let mut job = Box::pin(apply(state.browser.clone(), tasks, users));
            match job.as_mut().poll(&mut cx) {
                Poll::Pending => state.batch = Some(job),
                Poll::Ready(Ok(errors)) => state.errors.extend(errors),
                Poll::Ready(Err(e)) => {
                    state.errors.insert("profile".into(), e.to_string());
                }
            }
        }
    }
}
