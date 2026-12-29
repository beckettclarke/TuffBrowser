use super::{Action, INVALID, MISSING, uuid};
use crate::core::Core;
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    future::{Future, poll_fn},
    pin::Pin,
    sync::mpsc,
    task::{Context, Poll, Waker},
    thread,
};
use windows::{
    ApplicationModel::DataTransfer::{Clipboard, ClipboardContentOptions, DataPackage},
    Security::Credentials::UI::{
        UserConsentVerificationResult as Verification, UserConsentVerifier,
    },
    Win32::{
        Foundation::HWND,
        System::{Threading::GetCurrentThreadId, WinRT::IUserConsentVerifierInterop},
        UI::WindowsAndMessaging::{GetWindowThreadProcessId, KillTimer, SetTimer},
    },
    core::{HSTRING, Result as WinResult, factory},
};
use windows_future::IAsyncOperation;

type Answer = Box<dyn FnOnce(bool, Vec<String>)>;
type Task = Pin<Box<dyn Future<Output = ()>>>;
const HELLO: &str = "Windows Hello couldn’t verify you. Check your sign-in options and try again.";
const BUSY: &str = "Finish the current password or card request first.";

// One outstanding request on the window thread. Poll only while it runs so
// Hello and the Swift pipe never block the STA or need a nested message loop.
thread_local! {
    static ACTIVE: RefCell<Option<(usize, Task)>> = const { RefCell::new(None) };
}

unsafe extern "system" fn tick(_: HWND, _: u32, id: usize, _: u32) {
    ACTIVE.with(|slot| {
        let Ok(mut slot) = slot.try_borrow_mut() else {
            return;
        };
        if let Some((timer, task)) = slot.as_mut()
            && *timer == id
            && task
                .as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_ready()
        {
            unsafe {
                let _ = KillTimer(None, id);
            }
            *slot = None;
        }
    });
}

pub fn service(
    hwnd: HWND,
    core: Core,
    method: &str,
    params: &Value,
    prompt: impl Fn(Value, Answer) + 'static,
    done: impl FnOnce(Result<Value, String>) + 'static,
) {
    let action = match Action::parse(method, params) {
        Ok(a) => a,
        Err(e) => return done(Err(e.into())),
    };
    start(run(hwnd, core, action, prompt), done);
}

fn start(
    work: impl Future<Output = Result<bool, String>> + 'static,
    done: impl FnOnce(Result<Value, String>) + 'static,
) {
    ACTIVE.with(|slot| {
        let Ok(mut slot) = slot.try_borrow_mut() else {
            return done(Err(BUSY.into()));
        };
        if slot.is_some() {
            return done(Err(BUSY.into()));
        }
        let id = unsafe { SetTimer(None, 0, 25, Some(tick)) };
        if id == 0 {
            return done(Err(INVALID.into()));
        }
        *slot = Some((
            id,
            Box::pin(async move {
                let result = work.await;
                done(result.map(Value::Bool));
            }),
        ));
    });
}

fn owner(hwnd: HWND) -> Result<(), String> {
    if unsafe { GetWindowThreadProcessId(hwnd, None) == GetCurrentThreadId() } {
        Ok(())
    } else {
        Err("The requesting window has closed.".into())
    }
}

async fn receive<T>(rx: mpsc::Receiver<T>) -> Result<T, String> {
    poll_fn(|_| match rx.try_recv() {
        Ok(value) => Poll::Ready(Ok(value)),
        Err(mpsc::TryRecvError::Empty) => Poll::Pending,
        Err(_) => Poll::Ready(Err("The request stopped.".into())),
    })
    .await
}

async fn ask(core: &Core, method: &'static str, params: Value) -> Result<Value, String> {
    let (tx, rx) = mpsc::channel();
    let core = core.clone();
    thread::Builder::new()
        .spawn(move || {
            let _ = tx.send(core.ask(method, params));
        })
        .map_err(|_| "Couldn’t contact Tuff’s core.")?;
    receive(rx).await?
}

async fn verify(hwnd: HWND, reason: &str) -> Result<bool, String> {
    owner(hwnd)?;
    let verifier =
        factory::<UserConsentVerifier, IUserConsentVerifierInterop>().map_err(|_| HELLO)?;
    let request: IAsyncOperation<Verification> =
        unsafe { verifier.RequestVerificationForWindowAsync(hwnd, &HSTRING::from(reason)) }
            .map_err(|_| HELLO)?;
    match request.await {
        Ok(Verification::Verified) => {
            owner(hwnd)?;
            Ok(true)
        }
        Ok(Verification::Canceled) => Ok(false),
        _ => Err(HELLO.into()),
    }
}

fn copy(password: &str) -> WinResult<bool> {
    let data = DataPackage::new()?;
    data.SetText(&HSTRING::from(password))?;
    let options = ClipboardContentOptions::new()?;
    options.SetIsAllowedInHistory(false)?;
    options.SetIsRoamable(false)?;
    Clipboard::SetContentWithOptions(&data, &options)
}

async fn run(
    hwnd: HWND,
    core: Core,
    action: Action,
    prompt: impl Fn(Value, Answer),
) -> Result<bool, String> {
    owner(hwnd)?;
    let (method, params) = match action {
        Action::Card { profile, .. } => ("cards.list", json!({"profile":profile})),
        _ => ("passwords.list", json!({})),
    };
    let item = action.item(&ask(&core, method, params).await.map_err(|_| INVALID)?)?;
    // Even Add can replace an existing login with the same site and username.
    if !verify(hwnd, &action.reason(&item)?).await? {
        return Ok(false);
    }
    let secret = if let Some(id) = action.id() {
        let method = match action {
            Action::Card { .. } => "cards.reveal",
            _ => "passwords.reveal",
        };
        ask(&core, method, json!({"id":id}))
            .await
            .map_err(|_| MISSING)?
    } else {
        Value::Null
    };
    owner(hwnd)?;
    if matches!(action, Action::Copy(_)) {
        let password = secret["password"].as_str().ok_or(MISSING)?;
        return match copy(password) {
            Ok(true) => Ok(true),
            _ => Err("Couldn’t copy the password.".into()),
        };
    }

    let mut form = action.form(&item, &secret)?;
    drop(secret);
    loop {
        owner(hwnd)?;
        let (tx, rx) = mpsc::channel();
        prompt(
            form.clone(),
            Box::new(move |ok, fields| {
                let _ = tx.send((ok, fields));
            }),
        );
        // The window now owns the values. Retain only the field definitions
        // in case validation asks the user to correct their input.
        let fields = form["fields"].as_array_mut().ok_or(INVALID)?;
        for field in fields.iter_mut() {
            field["value"] = Value::Null;
        }
        let (accepted, values) = receive(rx).await?;
        if !accepted {
            return Ok(false);
        }
        owner(hwnd)?;
        if fields.len() != values.len() {
            return Err(INVALID.into());
        }
        let message = match action.save(&values) {
            Err(message) => message.to_owned(),
            Ok((method, data)) => match ask(&core, method, data).await {
                Ok(saved) if method == "passwords.save" && uuid(&saved["id"]).is_err() => {
                    return Err("The password couldn’t be saved.".into());
                }
                Ok(_) => return Ok(true),
                // Swift validates the card number and expiry.
                Err(message) if method == "cards.save" => message,
                Err(_) => return Err("The password couldn’t be saved.".into()),
            },
        };
        for (field, value) in fields.iter_mut().zip(values) {
            field["value"] = Value::String(value);
        }
        form["message"] = Value::String(message);
    }
}

pub(crate) fn autofill(
    hwnd: HWND,
    web: webview2_com::Microsoft::Web::WebView2::Win32::ICoreWebView2,
    core: Core,
    params: Value,
    done: impl FnOnce(Result<Value, String>) + 'static,
) {
    use super::forms;
    use crate::viewer::tools::{evaluate, world};
    let work = async move {
        const FIELD: &str = "Choose a sign-in, payment or address field on a secure page.";
        const CHANGED: &str = "The form changed. Choose the field again.";
        const EMPTY: &str = "There’s no matching saved item for this field.";
        let site = params["origin"].as_str().ok_or(FIELD)?;
        if !site.starts_with("https://") || super::origin(site).as_deref() != Some(site) {
            return Err(FIELD.into());
        }
        let (tx, rx) = mpsc::channel();
        let script = forms::script().ok_or(FIELD)?;
        world(&web, move |web, ctx| {
            evaluate(web, ctx, script, move |_, field| {
                let _ = tx.send((ctx, field));
                Ok(())
            })
        })?;
        let (ctx, request) = receive(rx).await?;
        let field = request["field"].as_str().ok_or(FIELD)?;
        let token = request["token"].as_str().ok_or(FIELD)?;
        if request["site"] != site {
            return Err(CHANGED.into());
        }
        let kind = request["kind"].as_str().ok_or(FIELD)?;
        let (matches, fill, title) = match kind {
            "cards" => ("cards.matches", "cards.fill", "Payment card"),
            "passwords" if params["passwords"] == true => {
                ("passwords.matches", "passwords.fill", "Login")
            }
            "contacts" if params["contacts"] == true => {
                ("contacts.matches", "contacts.fill", "Address")
            }
            _ => return Err("Turn on filling for this field in Settings.".into()),
        };
        let found = ask(
            &core,
            matches,
            json!({"origin":site,"page":site,"profile":params["profile"],"field":field}),
        )
        .await?;
        let choices = forms::choices(kind, field, &found);
        if choices.is_empty() {
            return Err(EMPTY.into());
        }
        let labels: Vec<_> = choices.iter().map(|(_, label)| label).collect();
        let prompt = json!({"title":format!("Fill on {site}?"),"symbol":"key.fill","confirm":"Fill",
            "fields":[{"label":title,"choices":labels}]});
        let (ok, values) = receive(crate::app::ask_page(&web, prompt)).await?;
        if !ok {
            return Ok(false);
        }
        let index = values
            .first()
            .and_then(|s| s.parse::<usize>().ok())
            .ok_or(INVALID)?;
        let (id, _) = choices.get(index).ok_or(INVALID)?;
        if !verify(
            hwnd,
            &format!("Fill your {} on {site}", title.to_lowercase()),
        )
        .await?
        {
            return Ok(false);
        }
        let reply = ask(
            &core,
            fill,
            json!({"id":id,"origin":site,"private":params["private"]}),
        )
        .await?;
        let expression = forms::fill(kind, field, token, site, &reply).ok_or(EMPTY)?;
        let (tx, rx) = mpsc::channel();
        evaluate(&web, ctx, expression, move |_, filled| {
            let _ = tx.send(filled == true);
            Ok(())
        })?;
        if !receive(rx).await? {
            return Err(CHANGED.into());
        }
        Ok(true)
    };
    start(work, done);
}
