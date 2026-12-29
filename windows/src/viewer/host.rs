use super::{
    files::{self, Document, Kind, LocalFile, Result, decode, error},
    native::{self, background},
    tools,
};
use crate::core::Core;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    cell::{Cell, RefCell},
    path::PathBuf,
    rc::Rc,
    sync::Arc,
};
use url::Url;
use webview2_com::{
    Microsoft::Web::WebView2::Win32::*, NavigationStartingEventHandler,
    NewWindowRequestedEventHandler, WebMessageReceivedEventHandler,
    WebResourceRequestedEventHandler, take_pwstr,
};
use windows::{
    Win32::UI::Shell::SHCreateMemStream,
    core::{BOOL, HSTRING, Interface, PWSTR, Result as WinResult, w},
};

type Link = Rc<dyn Fn(String)>;

pub struct Viewer {
    core: Core,
    settings: Value,
    private: bool,
    current: Option<Rc<Page>>,
    sites: Option<crate::sites::Sites>,
    link: Option<Link>,
    data: PathBuf,
}

struct Page {
    document: Arc<Document>,
    dirty: Cell<bool>,
    editor: RefCell<Option<Value>>,
    link: Option<Link>,
    data: PathBuf,
}

impl Viewer {
    pub fn new(core: Core) -> Self {
        let data = std::env::var_os("TUFF_DATA_DIR")
            .map(PathBuf::from)
            .or_else(|| {
                std::env::var_os("LOCALAPPDATA").map(|p| {
                    PathBuf::from(p)
                        .join(if cfg!(debug_assertions) {
                            "Tuff (Debug)"
                        } else {
                            "Tuff"
                        })
                        .join("Data")
                })
            })
            .unwrap_or_default();
        Self {
            core,
            settings: Value::Null,
            private: false,
            current: None,
            sites: None,
            link: None,
            data,
        }
    }

    pub fn handles(url: &str) -> bool {
        super::handles(url)
    }

    pub fn configure(&mut self, settings: &Value, is_private: bool) {
        self.settings = json!({"theme":settings["theme"],"viewers":settings["viewers"]});
        self.private = is_private;
    }

    pub fn bind_sites(&mut self, sites: crate::sites::Sites) {
        self.sites = Some(sites);
    }

    pub fn set_data_dir(&mut self, path: &std::path::Path) {
        self.data = path.to_owned();
    }

    /// The host opens outbound links in an ordinary tab. The file WebView
    /// cannot be reused for a site or for a second document.
    pub fn on_link(&mut self, open: impl Fn(String) + 'static) {
        self.link = Some(Rc::new(open));
    }

    pub fn dirty(&self) -> bool {
        self.current.as_ref().is_some_and(|page| page.dirty.get())
    }

    pub fn open(&mut self, web: &ICoreWebView2, url: &str) -> Result<()> {
        let file = LocalFile::parse(url)?;
        let mut prefs = self.settings.clone();
        if file.kind != Kind::Text && !self.private && self.data.is_absolute() {
            files::apply_preferences(&mut prefs, &files::preferences(&self.data));
        }
        let doc = Arc::new(Document::new(file, prefs, self.private));
        let page = Rc::new(Page {
            document: doc.clone(),
            dirty: Cell::new(false),
            editor: RefCell::new(None),
            link: self.link.clone(),
            data: self.data.clone(),
        });
        page.install(web, self.core.clone()).map_err(error)?;
        let mut address = doc.origin.clone();
        if let Some(hash) = doc.file.url.fragment() {
            address.push('#');
            address.push_str(hash);
        }
        unsafe { web.Navigate(&HSTRING::from(address)) }.map_err(error)?;
        self.current = Some(page);
        Ok(())
    }

    pub fn command(&mut self, web: &ICoreWebView2, cmd: &str, settings: &Value) -> Result<()> {
        if let Some(page) = &self.current {
            let doc = &page.document;
            let current = source(web).map_err(error)?;
            if doc.route(&current).is_none() {
                return Err("This viewer has closed".into());
            }
            let script = match cmd {
                "reload" | "reloadHard" => return unsafe { web.Reload() }.map_err(error),
                "print" if doc.file.kind == Kind::Pdf => "window.tuffPrint?.()",
                "print" => return print(web).map_err(error),
                "savePage" if doc.route(&current) == Some("editor") => {
                    "document.getElementById('save')?.click()"
                }
                "savePage" if doc.file.kind == Kind::Image => {
                    "document.getElementById('save')?.click()"
                }
                "savePage" if doc.file.kind == Kind::Pdf => {
                    "window.pdfTest?.isDirty() ? window.tuffSave(0) : window.pdfTest?.download()"
                }
                "savePage" => "window.tuffSave?.()",
                "find" if doc.file.kind == Kind::Pdf => "window.tuffFind?.(0)",
                "findPrevious" if doc.file.kind == Kind::Pdf => "window.tuffFind?.(-1)",
                "findNext" if doc.file.kind == Kind::Pdf => "window.tuffFind?.(1)",
                "zoomIn" if doc.file.kind != Kind::Text => "window.tuffZoom?.(1)",
                "zoomOut" if doc.file.kind != Kind::Text => "window.tuffZoom?.(-1)",
                "zoomReset" if doc.file.kind != Kind::Text => "window.tuffZoom?.(0)",
                _ => return Err("That command isn’t available for this file".into()),
            };
            return unsafe { web.ExecuteScript(&HSTRING::from(script), None) }.map_err(error);
        }
        if cmd == "zap" {
            return tools::zap(
                web,
                if self.private {
                    None
                } else {
                    self.sites.clone()
                },
            );
        }
        tools::command(&self.core, web, cmd, settings, &self.data, self.private)
    }
}

pub(super) fn source(web: &ICoreWebView2) -> WinResult<String> {
    let mut ptr = PWSTR::null();
    unsafe {
        web.Source(&mut ptr)?;
    }
    Ok(take_pwstr(ptr))
}

pub(super) fn print(web: &ICoreWebView2) -> WinResult<()> {
    unsafe {
        web.cast::<ICoreWebView2_16>()?
            .ShowPrintUI(COREWEBVIEW2_PRINT_DIALOG_KIND_BROWSER)
    }
}

fn post(web: &ICoreWebView2, body: Value) -> WinResult<()> {
    unsafe { web.PostWebMessageAsJson(&HSTRING::from(body.to_string())) }
}

fn toast(web: &ICoreWebView2, text: &str) -> WinResult<()> {
    post(web, json!({"viewer":"toast","text":text}))
}

impl Page {
    fn external(&self, uri: String, user: BOOL) {
        if user.as_bool()
            && let Some(open) = &self.link
            && Url::parse(&uri)
                .is_ok_and(|url| matches!(url.scheme(), "https" | "http") && url.has_host())
        {
            open(uri);
        }
    }

    fn install(self: &Rc<Self>, web: &ICoreWebView2, core: Core) -> WinResult<()> {
        let mut token = 0;
        let page = self.clone();
        unsafe {
            let settings = web.Settings()?;
            settings.SetAreHostObjectsAllowed(false)?;
            settings.SetAreDevToolsEnabled(false)?;
            settings.SetIsWebMessageEnabled(true)?;
            web.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut ptr = PWSTR::null();
                        args.Uri(&mut ptr)?;
                        let uri = take_pwstr(ptr);
                        if page.document.route(&uri).is_none() {
                            args.SetCancel(true)?;
                            let mut user = BOOL::default();
                            args.IsUserInitiated(&mut user)?;
                            page.external(uri, user);
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            web.add_FrameNavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(|_, args| {
                    if let Some(args) = args {
                        args.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            let page = self.clone();
            web.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        args.SetHandled(true)?;
                        let mut ptr = PWSTR::null();
                        args.Uri(&mut ptr)?;
                        let uri = take_pwstr(ptr);
                        let mut user = BOOL::default();
                        args.IsUserInitiated(&mut user)?;
                        page.external(uri, user);
                    }
                    Ok(())
                })),
                &mut token,
            )?;

            // Serve from memory. NavigateToString has a 2 MB limit and no
            // useful origin. No directory is ever mapped into the WebView.
            let doc = self.document.clone();
            web.AddWebResourceRequestedFilter(
                &HSTRING::from(format!("{}*", doc.origin)),
                COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
            )?;
            let env = web.cast::<ICoreWebView2_2>()?.Environment()?;
            web.add_WebResourceRequested(
                &WebResourceRequestedEventHandler::create(Box::new(move |_, args| {
                    let Some(args) = args else { return Ok(()) };
                    let mut ptr = PWSTR::null();
                    args.Request()?.Uri(&mut ptr)?;
                    let uri = take_pwstr(ptr);
                    let Some(route) = uri
                        .split('#')
                        .next()
                        .and_then(|s| s.strip_prefix(&doc.origin))
                    else {
                        return Ok(());
                    };
                    serve(&env, args, doc.clone(), core.clone(), route.to_owned())
                })),
                &mut token,
            )?;

            let page = self.clone();
            web.add_WebMessageReceived(
                &WebMessageReceivedEventHandler::create(Box::new(move |web, args| {
                    let (Some(web), Some(args)) = (web, args) else {
                        return Ok(());
                    };
                    let mut ptr = PWSTR::null();
                    args.Source(&mut ptr)?;
                    let from = take_pwstr(ptr);
                    if page.document.route(&from).is_none()
                        || page.document.route(&source(&web)?) != page.document.route(&from)
                    {
                        return Ok(());
                    }
                    args.WebMessageAsJson(&mut ptr)?;
                    if let Ok(msg) = serde_json::from_str::<Value>(&take_pwstr(ptr))
                        && page.document.accepts(&from, &msg)
                    {
                        page.receive(&web, &from, msg)?;
                    }
                    Ok(())
                })),
                &mut token,
            )
        }
    }

    fn receive(&self, web: &ICoreWebView2, from: &str, mut msg: Value) -> WinResult<()> {
        let doc = self.document.clone();
        let file = &doc.file;
        let op = msg["do"].as_str().unwrap_or("").to_owned();
        let editor = doc.route(from) == Some("editor");
        match op.as_str() {
            "dirty" => self.dirty.set(msg["on"] == true),
            "keep" if !doc.private && file.kind != Kind::Text && self.data.is_absolute() => {
                if files::remember(&self.data, &msg).is_err() {
                    return toast(web, "Couldn’t remember this viewer setting");
                }
            }
            "saved" if msg["ok"] == true => self.dirty.set(false),
            "toast" => return toast(web, msg["text"].as_str().unwrap_or("")),
            "print" => return print(web),
            "copyText" => return native::copy_text(msg["text"].as_str().unwrap_or("")),
            "markup" if file.kind == Kind::Image && !editor => {
                self.editor.replace(Some(json!({"viewer":"edit","name":file.name(),"heading":format!("Markup – {}",file.name()),"scale":1,"png":msg["png"].take()})));
                unsafe {
                    web.Navigate(&HSTRING::from(format!("{}editor", doc.origin)))?;
                }
            }
            "ready" if editor => {
                if let Some(payload) = self.editor.borrow().as_ref() {
                    unsafe {
                        web.PostWebMessageAsJson(&HSTRING::from(payload.to_string()))?;
                    }
                }
            }
            "close" if editor => {
                self.editor.replace(None);
                unsafe {
                    web.Navigate(&HSTRING::from(&doc.origin))?;
                }
            }
            "plain" if file.kind == Kind::Pdf => unsafe {
                web.Navigate(&HSTRING::from(format!("{}plain", doc.origin)))?;
            },
            "map" if file.kind == Kind::Image => {
                if let (Some(lat), Some(lon)) = (msg["lat"].as_f64(), msg["lon"].as_f64())
                    && lat.abs() <= 90.
                    && lon.abs() <= 180.
                {
                    self.external(format!("https://www.openstreetmap.org/?mlat={lat}&mlon={lon}#map=15/{lat}/{lon}"),true.into());
                }
            }
            "reveal" => {
                let _ = std::process::Command::new("explorer.exe")
                    .arg(format!("/select,{}", file.path.display()))
                    .spawn();
            }
            "file" | "signed" | "signature" | "write" | "copyOut" | "export"
                if file.kind != Kind::Pdf => {}
            "copyTextFile" | "writeText" if file.kind != Kind::Text => {}
            "save" | "copy" | "text" | "gif" if file.kind != Kind::Image => {}
            "file" | "signed" | "signature" | "write" | "copyOut" | "export" | "writeText"
            | "copyTextFile" | "save" | "copy" | "text" | "gif" | "openApp" => {
                let ask = msg["ask"].as_u64();
                let (web, from, data) = (
                    web.clone(),
                    from.split('#').next().unwrap_or_default().to_owned(),
                    self.data.clone(),
                );
                background(
                    move || answer(&doc, msg, data),
                    move |result| {
                        if !source(&web).is_ok_and(|s| s.split('#').next() == Some(from.as_str())) {
                            return;
                        }
                        let mut reply = match result {
                            Ok(value) => value,
                            Err(why) => {
                                let _ = toast(&web, &why);
                                json!({"ok":false,"failed":why,"error":why})
                            }
                        };
                        if let Some(note) = reply["notice"].as_str() {
                            let _ = toast(&web, note);
                        }
                        if ask.is_some() || matches!(op.as_str(), "writeText" | "copyTextFile") {
                            reply["ask"] = json!(ask);
                            reply["viewer"] = json!(if op == "text" { "text" } else { "reply" });
                            let _ = post(&web, reply);
                        }
                    },
                );
            }
            _ => {}
        }
        Ok(())
    }
}

fn serve(
    env: &ICoreWebView2Environment,
    args: ICoreWebView2WebResourceRequestedEventArgs,
    doc: Arc<Document>,
    core: Core,
    route: String,
) -> WinResult<()> {
    let wait = unsafe { args.GetDeferral()? };
    let env = env.clone();
    let binary = route == "data";
    background(
        move || response(&doc, &core, &route),
        move |result| {
            let (mime, body, status) = match result {
                Ok((mime, body)) => (mime, body, 200),
                Err(why) => (
                    "text/html; charset=utf-8",
                    files::failed(&why).into_bytes(),
                    if binary { 404 } else { 200 },
                ),
            };
            let headers = format!(
                "Content-Type: {mime}\r\n\
            X-Content-Type-Options: nosniff\r\n\
            Cache-Control: no-store\r\n\
            Referrer-Policy: no-referrer\r\n\
            Cross-Origin-Resource-Policy: same-origin\r\n\
            Cross-Origin-Opener-Policy: same-origin\r\n\
            Content-Security-Policy: frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
            );
            unsafe {
                if let Some(stream) = SHCreateMemStream(Some(&body))
                    && let Ok(reply) = env.CreateWebResourceResponse(
                        &stream,
                        status,
                        if status == 200 {
                            w!("OK")
                        } else {
                            w!("Not Found")
                        },
                        &HSTRING::from(headers),
                    )
                {
                    let _ = args.SetResponse(&reply);
                }
                let _ = wait.Complete();
            }
        },
    );
    Ok(())
}

fn response(doc: &Document, core: &Core, route: &str) -> Result<(&'static str, Vec<u8>)> {
    match route {
        "" | "editor" if route.is_empty() || doc.file.kind == Kind::Image => {
            let html = doc.html(
                &files::pages()?.join("viewers"),
                route == "editor",
                |params| core.ask("viewer.page", params),
            )?;
            Ok(("text/html; charset=utf-8", html.into_bytes()))
        }
        "data" if doc.file.kind != Kind::Text => Ok(("application/octet-stream", doc.file.read()?)),
        "plain" if doc.file.kind == Kind::Pdf => Ok(("application/pdf", doc.file.read()?)),
        _ => Ok(("text/plain", Vec::new())),
    }
}

fn answer(doc: &Document, msg: Value, data: PathBuf) -> Result<Value> {
    let file = &doc.file;
    let name = msg["name"].as_str().unwrap_or(file.name());
    let signature = data.join("signature.sealed");
    match msg["do"].as_str().unwrap_or("") {
        "file" => {
            let bytes = files::pdf_part(
                &files::pages()?.join("viewers"),
                msg["name"].as_str().unwrap_or(""),
            )?;
            Ok(json!({"data": STANDARD.encode(bytes)}))
        }
        "signed" => {
            let png = if doc.private || !data.is_absolute() {
                None
            } else {
                native::signature(&signature)?
            };
            Ok(json!({"png":png.map(|bytes| STANDARD.encode(bytes))}))
        }
        "signature" => {
            if doc.private || !data.is_absolute() {
                return Err("Your signature won’t be kept in this window".into());
            }
            let png = if msg["png"].is_null() {
                None
            } else {
                Some(decode(&msg["png"])?)
            };
            native::keep_signature(&signature, png.as_deref())?;
            Ok(json!({}))
        }
        "openApp" => {
            if msg["data"].is_string() {
                let Some(path) = rfd::FileDialog::new()
                    .set_file_name(file.name())
                    .save_file()
                else {
                    return Ok(json!({}));
                };
                files::save(&path, &decode(&msg["data"])?)?;
                native::open_with(&path).map_err(error)?;
            } else {
                native::open_with(&file.path).map_err(error)?;
            }
            Ok(json!({}))
        }
        "copy" => {
            native::copy_image(&decode(&msg["png"])?).map_err(error)?;
            Ok(json!({"notice":"Copied image"}))
        }
        "text" => Ok(json!({"lines":native::ocr(&decode(&msg["png"])?).map_err(error)?})),
        "write" | "writeText" => {
            file.write(&msg)?;
            Ok(json!({"ok":true,"saved":true,"notice":"Changes saved"}))
        }
        _ => {
            let op = msg["do"].as_str().unwrap_or("");
            let mut output = name.to_owned();
            let bytes = match op {
                "save" => {
                    output = file
                        .path
                        .with_extension("png")
                        .file_name()
                        .unwrap_or_default()
                        .to_string_lossy()
                        .into_owned();
                    decode(&msg["png"])?
                }
                "gif" => native::gif(&decode(&msg["png"])?).map_err(error)?,
                "copyTextFile" => file.text_copy(msg["text"].as_str().ok_or("Missing text")?)?,
                "copyOut" | "export" => decode(&msg["data"])?,
                _ => return Err("Unsupported operation".into()),
            };
            let ok = native::save_as(&output, &bytes)?;
            Ok(json!({"ok":ok,"notice":ok.then_some("Saved a copy")}))
        }
    }
}
