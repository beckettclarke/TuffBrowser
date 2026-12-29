//! All WebView2 objects live on the UI thread. The event handler only takes a
//! deferral and enqueues the operation, so the picker cannot reenter WebView2
//! from inside a DownloadStarting callback.
use super::*;
use std::{cell::RefCell, collections::HashMap, rc::Rc, sync::mpsc};
use webview2_com::{
    DownloadStartingEventHandler, GetCookiesCompletedHandler, Microsoft::Web::WebView2::Win32::*,
    take_pwstr,
};
use windows::core::{BOOL, HSTRING, Interface, PWSTR, Result as WinResult};

fn string(read: impl FnOnce(*mut PWSTR) -> WinResult<()>) -> String {
    let mut out = PWSTR::null();
    if read(&mut out).is_err() {
        return String::new();
    }
    take_pwstr(out)
}

struct Profile {
    cookies: ICoreWebView2CookieManager,
    user_agent: String,
}

#[derive(Default)]
pub(super) struct Web {
    pending: Rc<RefCell<Vec<Pending>>>,
    profiles: RefCell<HashMap<(bool, String), Profile>>,
}

struct Pending {
    owner: usize,
    args: ICoreWebView2DownloadStartingEventArgs,
    deferral: ICoreWebView2Deferral,
    private: bool,
    profile: Option<String>,
    source: String,
    at: Instant,
    cancel: bool,
}

impl Drop for Pending {
    fn drop(&mut self) {
        unsafe {
            let _ = self.args.SetCancel(self.cancel);
            let _ = self.deferral.Complete();
        }
    }
}

pub(super) struct Native {
    owner: usize,
    operation: ICoreWebView2DownloadOperation,
    pending: Option<Pending>,
}

impl Native {
    pub fn expired(&self) -> bool {
        self.pending
            .as_ref()
            .is_some_and(|pending| pending.at.elapsed() > Duration::from_secs(20))
    }
    pub fn release(&mut self, cancel: bool) {
        if let Some(mut pending) = self.pending.take() {
            pending.cancel = cancel;
        }
    }
    pub fn cancel(&mut self) {
        if self.pending.is_some() {
            self.release(true);
        } else {
            let _ = unsafe { self.operation.Cancel() };
        }
    }
    pub fn pause(&self) -> bool {
        unsafe { self.operation.Pause().is_ok() }
    }
    fn resumable(&self) -> bool {
        let mut yes = BOOL::default();
        unsafe { self.operation.CanResume(&mut yes).is_ok() && yes.as_bool() }
    }
    pub fn resume(&self) -> bool {
        self.resumable() && unsafe { self.operation.Resume().is_ok() }
    }
}

impl Downloads {
    pub fn needs(&self, web: &ICoreWebView2) -> bool {
        let owner = web.as_raw() as usize;
        self.web.pending.borrow().iter().any(|p| p.owner == owner)
            || self.items.iter().any(|i| {
                matches!(i.state, State::Running | State::Paused)
                    && i.native.as_ref().is_some_and(|n| n.owner == owner)
            })
    }

    pub fn attach(&self, web: &ICoreWebView2, _settings: &Value, private: bool) -> WinResult<()> {
        let owner = web.as_raw() as usize;
        let pending = Rc::downgrade(&self.web.pending);
        unsafe {
            let web = web.cast::<ICoreWebView2_4>()?;
            let profile = web
                .cast::<ICoreWebView2_13>()
                .and_then(|w| w.Profile())
                .ok()
                .map(|p| string(|s| p.ProfileName(s)))
                .filter(|p| !p.is_empty());
            if let Some(name) = &profile
                && let Ok(cookies) = web.CookieManager()
            {
                let user_agent = web
                    .Settings()
                    .and_then(|settings| settings.cast::<ICoreWebView2Settings2>())
                    .map(|settings| string(|s| settings.UserAgent(s)))
                    .unwrap_or_default();
                self.web.profiles.borrow_mut().insert(
                    (private, name.to_ascii_lowercase()),
                    Profile {
                        cookies,
                        user_agent,
                    },
                );
            }
            let handler = DownloadStartingEventHandler::create(Box::new(move |sender, args| {
                let Some(args) = args else {
                    return Ok(());
                };
                args.SetHandled(true)?;
                let Some(queue) = pending.upgrade() else {
                    return args.SetCancel(true);
                };
                let source = sender.map(|w| string(|s| w.Source(s))).unwrap_or_default();
                let deferral = args.GetDeferral()?;
                queue.borrow_mut().push(Pending {
                    owner,
                    args,
                    deferral,
                    private,
                    profile: profile.clone(),
                    source,
                    at: Instant::now(),
                    cancel: true,
                });
                Ok(())
            }));
            web.add_DownloadStarting(&handler, &mut 0)
        }
    }

    pub(super) fn accept_pending(&mut self) {
        let pending = self.web.pending.take();
        if pending.is_empty() {
            return;
        }
        for request in pending {
            if let Err(e) = self.accept(request) {
                eprintln!("Couldn’t save the download: {e}");
            }
        }
        self.save();
    }

    fn accept(&mut self, request: Pending) -> Result<(), String> {
        let name = string(|s| unsafe { request.args.ResultFilePath(s) });
        let name = clean_name(name.rsplit(['\\', '/']).next().unwrap_or_default());
        let Some(path) = self.choose(&name, None) else {
            return Ok(());
        };
        let op = unsafe { request.args.DownloadOperation() }.map_err(|e| e.to_string())?;
        let url = string(|s| unsafe { op.Uri(s) });
        let mut item = Item::new(&url, path, request.private, request.profile.clone());
        let destination = prepare_folder(&item.path)
            .map_err(|e| e.to_string())
            .and_then(|()| unsafe {
                request
                    .args
                    .SetResultFilePath(&HSTRING::from(item.path.as_os_str()))
                    .map_err(|e| e.to_string())
            });
        if let Err(reason) = destination {
            // Dropping the pending request cancels WebView2's default save.
            item.state = State::Failed;
            item.reason = Some(reason);
            self.insert(item);
            return Ok(());
        }
        let mut total = 0;
        let _ = unsafe { op.TotalBytesToReceive(&mut total) };
        item.total = total.max(0);
        let handoff = total >= 2 << 20 && is_web(&url) && self.active() < self.http.max_active;
        if handoff {
            let mut transfer = Transfer::new(&url);
            transfer.total = total;
            transfer.destination = Some(item.path.clone());
            transfer.overwrite = self.ask && item.path.is_file();
            self.web.user_agent(&item, &mut transfer);
            if let Some(from) = transfer::referrer(&request.source, &url) {
                transfer.headers.insert("Referer".into(), from);
            }
            item.transfer = Some(transfer);
        }
        let mut native = Native {
            owner: request.owner,
            operation: op,
            pending: Some(request),
        };
        if !handoff {
            native.release(false);
        }
        item.native = Some(native);
        item.running();
        self.insert(item);
        if handoff {
            self.start(0, true);
        }
        Ok(())
    }
}

impl Web {
    pub fn forget_private(&self) {
        self.profiles
            .borrow_mut()
            .retain(|(private, _), _| !*private);
        self.pending.borrow_mut().retain(|pending| !pending.private);
    }

    pub fn user_agent(&self, item: &Item, transfer: &mut Transfer) {
        if let Some(name) = &item.profile
            && let Some(profile) = self
                .profiles
                .borrow()
                .get(&(item.private, name.to_ascii_lowercase()))
            && !profile.user_agent.is_empty()
        {
            transfer
                .headers
                .insert("User-Agent".into(), profile.user_agent.clone());
        }
    }

    pub fn cookies(&self, item: &Item, address: &str, reply: mpsc::Sender<String>) {
        let Some(name) = &item.profile else {
            return;
        };
        let profiles = self.profiles.borrow();
        let Some(profile) = profiles.get(&(item.private, name.to_ascii_lowercase())) else {
            return;
        };
        unsafe {
            let handler = GetCookiesCompletedHandler::create(Box::new(move |result, list| {
                let mut values = Vec::new();
                if result.is_ok()
                    && let Some(list) = list
                {
                    let mut count = 0;
                    list.Count(&mut count)?;
                    for i in 0..count {
                        if let Ok(cookie) = list.GetValueAtIndex(i) {
                            let name = string(|s| cookie.Name(s));
                            let value = string(|s| cookie.Value(s));
                            if !name.is_empty() {
                                values.push(format!("{name}={value}"));
                            }
                        }
                    }
                }
                let _ = reply.send(values.join("; "));
                Ok(())
            }));
            let _ = profile
                .cookies
                .GetCookies(&HSTRING::from(address), &handler);
        }
    }
}

impl Item {
    pub(super) fn poll_native(&mut self) {
        let Some(native) = &self.native else {
            return;
        };
        let mut state = COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS;
        let mut total = 0;
        unsafe {
            let _ = native.operation.BytesReceived(&mut self.received);
            let _ = native.operation.TotalBytesToReceive(&mut total);
            self.total = self.total.max(total);
            if native.operation.State(&mut state).is_err() {
                self.native = None;
                self.state = State::Failed;
                self.reason = Some("Its window was closed".into());
                return;
            }
            match state {
                COREWEBVIEW2_DOWNLOAD_STATE_COMPLETED => {
                    self.native = None;
                    self.finish();
                }
                COREWEBVIEW2_DOWNLOAD_STATE_INTERRUPTED => {
                    let mut reason = COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NONE;
                    let _ = native.operation.InterruptReason(&mut reason);
                    if reason == COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_PAUSED {
                        self.state = State::Paused;
                    } else {
                        if !native.resumable() {
                            self.native = None;
                        }
                        self.state = State::Failed;
                        self.reason = Some(why(reason).into());
                    }
                }
                _ => {
                    self.state = State::Running;
                    self.reason = None;
                }
            }
        }
    }
}

fn why(reason: COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON) -> &'static str {
    match reason {
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_NO_SPACE => "Not enough space on the disk",
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_ACCESS_DENIED => {
            "Windows wouldn’t let Tuff save there"
        }
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_NAME_TOO_LONG => "The file’s name is too long",
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_MALICIOUS
        | COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_BLOCKED_BY_POLICY
        | COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_FILE_SECURITY_CHECK_FAILED => "Blocked as unsafe",
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_USER_CANCELED => "Stopped",
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_SERVER_FORBIDDEN
        | COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_SERVER_UNAUTHORIZED => {
            "The site wouldn’t give the file"
        }
        COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NETWORK_FAILED
        | COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NETWORK_DISCONNECTED
        | COREWEBVIEW2_DOWNLOAD_INTERRUPT_REASON_NETWORK_TIMEOUT => "The connection was lost",
        _ => "It didn’t finish",
    }
}
