//! One translation at a time per tab. A second command restores the document.
//! CDP and the private translator stay on the WebView's UI apartment. Network
//! requests, file verification and prompts run off the UI thread.
use super::{
    bergamot::{self, Plan},
    bergamot_web::Engine,
    files::{self, Result, error},
    host::source,
    requests,
    tools::{evaluate, say},
};
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::HashMap,
    future::{Future, poll_fn},
    path::PathBuf,
    pin::Pin,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, TryRecvError},
    },
    task::{Context, Poll, Waker},
    time::Instant,
};
use uuid::Uuid;
use webview2_com::{
    Microsoft::Web::WebView2::Win32::ICoreWebView2 as Web, NavigationStartingEventHandler,
};
use windows::Win32::{
    Foundation::HWND,
    UI::WindowsAndMessaging::{KillTimer, SetTimer},
};

type Stop = Arc<AtomicBool>;
struct Job {
    page: Web,
    stop: Stop,
    navigation: i64,
    work: Pin<Box<dyn Future<Output = ()>>>,
}

impl Drop for Job {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        unsafe {
            let _ = self.page.remove_NavigationStarting(self.navigation);
        }
    }
}

thread_local! {
    static JOBS: RefCell<HashMap<usize, Job>> = RefCell::new(HashMap::new());
}

unsafe extern "system" fn poll(_: HWND, _: u32, id: usize, _: u32) {
    let Some(mut job) = JOBS.with_borrow_mut(|jobs| jobs.remove(&id)) else {
        return;
    };
    if job.stop.load(Ordering::Relaxed)
        || job
            .work
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
            .is_ready()
    {
        unsafe {
            let _ = KillTimer(None, id);
        }
    } else {
        JOBS.with_borrow_mut(|jobs| jobs.insert(id, job));
    }
}

pub(super) async fn wait<T>(rx: Receiver<T>, seconds: u64) -> Result<T> {
    let start = Instant::now();
    poll_fn(|_| match rx.try_recv() {
        Ok(value) => Poll::Ready(Ok(value)),
        Err(TryRecvError::Disconnected) => Poll::Ready(Err("Translation stopped".into())),
        _ if start.elapsed().as_secs() >= seconds => {
            Poll::Ready(Err("Translation timed out".into()))
        }
        _ => Poll::Pending,
    })
    .await
}

async fn worker<T: Send + 'static>(work: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    let (send, rx) = mpsc::channel();
    std::thread::Builder::new()
        .spawn(move || {
            let _ = send.send(work());
        })
        .map_err(error)?;
    wait(rx, 3600).await?
}

fn request(web: &Web, context: i64, js: String) -> Result<Receiver<Value>> {
    let (send, rx) = mpsc::channel();
    evaluate(web, context, js, move |_, answer| {
        let _ = send.send(answer);
        Ok(())
    })?;
    Ok(rx)
}

pub(super) async fn eval(web: &Web, context: i64, js: String) -> Result<Value> {
    wait(request(web, context, js)?, 120).await
}

pub(super) fn start(
    web: &Web,
    context: i64,
    target: String,
    fallback: String,
    folder: PathBuf,
    private: bool,
) -> Result<()> {
    let url = url::Url::parse(&source(web).map_err(error)?).map_err(error)?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err("Choose a website first".into());
    }
    let site = url.host_str().ok_or("Choose a website first")?.to_owned();
    let shared = std::fs::read_to_string(files::pages()?.join("translate.js")).map_err(error)?;
    // Supply the shared script with a local bridge, without publishing a
    // window.webkit handler on the page or enabling host messaging.
    let run = Uuid::new_v4().simple().to_string();
    let js = format!(
        "({})('{run}',{},webkit=>{{\n{}\n}})",
        include_str!("translate.js"),
        json!(target),
        shared.replace("window.webkit", "webkit")
    );
    let stop = Stop::default();
    let cancel = stop.clone();
    let mut navigation = 0;
    unsafe {
        web.add_NavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |_, _| {
                cancel.store(true, Ordering::Relaxed);
                Ok(())
            })),
            &mut navigation,
        )
        .map_err(error)?;
    }
    let timer = unsafe { SetTimer(None, 0, 20, Some(poll)) };
    if timer == 0 {
        unsafe {
            let _ = web.remove_NavigationStarting(navigation);
        }
        return Err("Couldn’t start translation".into());
    }
    let session = Session {
        web: web.clone(),
        context,
        run,
        stop: stop.clone(),
        timer,
    };
    let work = Box::pin(async move {
        if session
            .translate(js, site, folder, fallback, private)
            .await
            .is_err()
            && session.restore().await
        {
            say(&session.web, "Couldn’t translate this page");
        }
    });
    JOBS.with_borrow_mut(|jobs| {
        jobs.retain(|&id, job| {
            if job.page != *web {
                return true;
            }
            unsafe {
                let _ = KillTimer(None, id);
            }
            false
        });
        jobs.insert(
            timer,
            Job {
                page: web.clone(),
                stop,
                navigation,
                work,
            },
        );
    });
    Ok(())
}

struct Session {
    web: Web,
    context: i64,
    run: String,
    stop: Stop,
    timer: usize,
}

impl Session {
    fn guarded(&self, expression: &str) -> String {
        format!(
            "window.__tuffTranslation==='{}' && ({expression})",
            self.run
        )
    }

    async fn page(&self, expression: &str) -> Result<Value> {
        let answer = eval(&self.web, self.context, self.guarded(expression)).await?;
        if answer == false {
            return Err("Translation cancelled".into());
        }
        Ok(answer)
    }

    async fn restore(&self) -> bool {
        self.page("window.__tuffTranslation=null, window.__tuffTranslate.restore(),true")
            .await
            .is_ok()
    }

    async fn translate(
        &self,
        js: String,
        site: String,
        folder: PathBuf,
        fallback: String,
        private: bool,
    ) -> Result<()> {
        let sample = eval(&self.web, self.context, js).await?;
        if sample.is_null() || sample["restored"] == true {
            return Ok(());
        }
        if sample["local"] == true {
            say(&self.web, "Translated on this PC");
            return Ok(());
        }
        let from = sample["source"]
            .as_str()
            .and_then(requests::language)
            .unwrap_or("auto".into());
        let to = sample["target"]
            .as_str()
            .and_then(requests::language)
            .unwrap_or("en".into());
        if sample["same"] == true || from == to {
            if from == to {
                self.restore().await;
            }
            say(&self.web, "This page is already in your language");
            return Ok(());
        }
        let (src, dest) = (from.clone(), to.clone());
        let plan = worker(move || Ok(Plan::find(&folder, &src, &dest))).await?;
        let missing = plan.as_ref().map(|p| p.missing);
        let choice = match bergamot::choice(missing, &fallback, private) {
            Some(choice) => Some(choice),
            None => ask(&self.web, &site, missing).await?,
        };
        let Some(choice) = choice else {
            self.restore().await;
            return Ok(());
        };
        self.page("true").await?;
        let plan = if choice == bergamot::Choice::Offline {
            let plan = plan.ok_or("No language pack")?;
            if plan.missing > 0 {
                say(&self.web, "Downloading languages for offline translation…");
                let stop = self.stop.clone();
                Some(
                    worker(move || {
                        plan.download(|| stop.load(Ordering::Relaxed))?;
                        Ok(plan)
                    })
                    .await?,
                )
            } else {
                Some(plan)
            }
        } else {
            None
        };
        let mut engine = None;
        let mut announce = true;
        loop {
            let pairs = self.page("window.__tuffTranslate.collect()").await?;
            let pairs: Vec<(i64, String)> = serde_json::from_value(pairs).map_err(error)?;
            if pairs.iter().map(|(_, text)| text.len()).sum::<usize>() > 2_000_000 {
                return Err("This page has too much text to translate".into());
            }
            if announce {
                say(&self.web, "Translating this page…");
            }
            for batch in pairs.chunks(if plan.is_some() { 40 } else { 400 }) {
                let translated = if let Some(plan) = &plan {
                    if engine.is_none() {
                        engine = Some(Engine::open(&self.web, plan).await?);
                    }
                    let engine = engine.as_ref().ok_or("Missing translator")?;
                    json!(engine.translate(plan, batch).await?)
                } else {
                    let (src, dest, stop, pairs) =
                        (from.clone(), to.clone(), self.stop.clone(), json!(batch));
                    worker(move || google(&pairs, &src, &dest, &stop)).await?
                };
                self.page(&format!("window.__tuffTranslate.apply({translated}),true"))
                    .await?;
            }
            if announce {
                say(
                    &self.web,
                    if plan.is_some() {
                        "Translated on this PC"
                    } else {
                        "Translated with Google"
                    },
                );
                self.page("window.__tuffTranslate.watch(),true").await?;
                announce = false;
            }
            // Wait in the isolated world for the shared script's next change.
            // Release model memory after three idle minutes, reloading on demand.
            let rx = request(&self.web, self.context, self.guarded("window.__tuffMore()"))?;
            let start = Instant::now();
            unsafe {
                SetTimer(None, self.timer, 500, Some(poll));
            }
            let more = poll_fn(|_| {
                if start.elapsed().as_secs() >= 180 {
                    engine = None;
                }
                match rx.try_recv() {
                    Ok(value) => Poll::Ready(value == true),
                    Err(TryRecvError::Disconnected) => Poll::Ready(false),
                    _ => Poll::Pending,
                }
            })
            .await;
            if !more {
                return Ok(());
            }
            unsafe {
                SetTimer(None, self.timer, 20, Some(poll));
            }
        }
    }
}

async fn ask(web: &Web, site: &str, missing: Option<u64>) -> Result<Option<bergamot::Choice>> {
    if let Some(bytes) = missing {
        let mb = bytes.div_ceil(1_000_000);
        let prompt = json!({
            "title":"Translate this page?",
            "message":format!("Download {mb} MB of language files from Mozilla to translate {site} privately on this PC. They also work offline."),
            "checkbox":"Use Google Translate instead and send this page’s text to Google",
            "confirm":"Translate"
        });
        let (accepted, values) = wait(crate::app::ask_page(web, prompt), 300).await?;
        return Ok(
            accepted.then_some(if values.first().is_some_and(|value| value == "true") {
                bergamot::Choice::Google
            } else {
                bergamot::Choice::Offline
            }),
        );
    }
    let prompt = json!({
        "title":"Translate with Google?",
        "message":format!("Send the text of {site} to Google Translate for this page?"),
        "confirm":"Translate"
    });
    let (accepted, _) = wait(crate::app::ask_page(web, prompt), 300).await?;
    Ok(accepted.then_some(bergamot::Choice::Google))
}

fn google(pairs: &Value, from: &str, to: &str, stop: &Stop) -> Result<Value> {
    let client = bergamot::client(20);
    let url = format!(
        "https://translate.googleapis.com/translate_a/t?client=gtx&sl={from}&tl={to}&format=text"
    );
    let mut translated: Vec<(i64, String)> = Vec::new();
    for chunk in requests::batches(pairs)? {
        if stop.load(Ordering::Relaxed) {
            return Err("Translation cancelled".into());
        }
        let mut reply = client
            .post(&url)
            .send_form(chunk.iter().map(|(_, text)| ("q", *text)))
            .map_err(error)?;
        let bytes = reply
            .body_mut()
            .with_config()
            .limit(2_000_000)
            .read_to_vec()
            .map_err(error)?;
        let items: Vec<Value> = serde_json::from_slice(&bytes).map_err(error)?;
        if items.len() != chunk.len() {
            return Err("Incomplete translation".into());
        }
        for ((id, _), item) in chunk.into_iter().zip(items) {
            let text = item
                .as_str()
                .or_else(|| item[0].as_str())
                .ok_or("Unexpected translation")?;
            if let Some((previous, value)) = translated.last_mut()
                && *previous == id
            {
                value.push_str(text);
            } else {
                translated.push((id, text.to_owned()));
            }
        }
    }
    Ok(json!(translated))
}
