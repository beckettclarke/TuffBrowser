//! Commands on ordinary sites. Web messaging stays off. Run extraction and
//! DOM changes in the same isolated world, bound to the original document.
use super::{
    files::{self, Result, error},
    host::{print, source},
    native::{self, background},
    requests,
};
use crate::core::Core;
use serde_json::{Value, json};
use std::path::Path;
use webview2_com::{
    CallDevToolsProtocolMethodCompletedHandler, Microsoft::Web::WebView2::Win32::ICoreWebView2,
};
use windows::core::HSTRING;

type Web = ICoreWebView2;

pub(super) fn say(web: &Web, text: &str) {
    let script = format!(
        r#"(() => {{
        const note = document.createElement('div');
        note.style.cssText='all:initial;position:fixed;bottom:28px;left:50%;transform:translateX(-50%);border-radius:22px;padding:10px 18px;z-index:2147483647;color:white;background:#17191ef5;font:14px system-ui;pointer-events:none';
        note.setAttribute('role','status');
        note.translate=false;
        note.textContent={};
        document.documentElement.append(note);
        setTimeout(()=>note.remove(),3500);
    }})()"#,
        json!(text)
    );
    unsafe {
        let _ = web.ExecuteScript(&HSTRING::from(script), None);
    }
}

pub(crate) fn cdp(
    web: &Web,
    method: &str,
    params: Value,
    done: impl FnOnce(&Web, Value) -> Result<()> + 'static,
) -> Result<()> {
    let url = source(web).map_err(error)?;
    let view = web.clone();
    let callback =
        CallDevToolsProtocolMethodCompletedHandler::create(Box::new(move |status, text| {
            if source(&view).ok().as_ref() != Some(&url) {
                return Ok(());
            }
            let result = status
                .map_err(error)
                .and_then(|()| serde_json::from_str(&text).map_err(error))
                .and_then(|v| done(&view, v));
            if let Err(reason) = result {
                say(&view, &reason);
            }
            Ok(())
        }));
    unsafe {
        web.CallDevToolsProtocolMethod(
            &HSTRING::from(method),
            &HSTRING::from(params.to_string()),
            &callback,
        )
    }
    .map_err(error)
}

pub(crate) fn world(web: &Web, done: impl FnOnce(&Web, i64) -> Result<()> + 'static) -> Result<()> {
    cdp(web, "Page.getFrameTree", json!({}), move |web, tree| {
        let frame = tree["frameTree"]["frame"]["id"]
            .as_str()
            .ok_or("This page has no main frame")?;
        cdp(
            web,
            "Page.createIsolatedWorld",
            json!({"frameId":frame,"worldName":"Tuff page tools"}),
            move |web, answer| {
                done(
                    web,
                    answer["executionContextId"]
                        .as_i64()
                        .ok_or("This page is no longer available")?,
                )
            },
        )
    })
}

pub(crate) fn evaluate(
    web: &Web,
    context: i64,
    js: String,
    done: impl FnOnce(&Web, Value) -> Result<()> + 'static,
) -> Result<()> {
    let mut params =
        json!({"expression":js, "awaitPromise":true, "returnByValue":true, "userGesture":true});
    if context > 0 {
        params["contextId"] = json!(context);
    }
    cdp(web, "Runtime.evaluate", params, move |web, mut output| {
        if output.get("exceptionDetails").is_some() {
            return Err("That action isn’t available on this page".into());
        }
        done(web, output["result"]["value"].take())
    })
}

fn ignore(_: &Web, _: Value) -> Result<()> {
    Ok(())
}

pub(super) fn command(
    core: &Core,
    web: &Web,
    cmd: &str,
    settings: &Value,
    data: &Path,
    private: bool,
) -> Result<()> {
    match cmd {
        "reader" => {
            let core = core.clone();
            let prefs = settings["reader"].clone();
            world(web, move |web, context| {
                evaluate(
                    web,
                    context,
                    "(window.__tuffReader ? (window.__tuffReader.close(),true) : false)".into(),
                    move |web, closed| {
                        if closed != true {
                            reader(&core, web, context, prefs);
                        }
                        Ok(())
                    },
                )
            })
        }
        "translate" => {
            let target = settings["general"]["translationLanguage"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            let fallback = settings["privacy"]["translationFallback"]
                .as_str()
                .unwrap_or("ask")
                .to_lowercase();
            let folder = data.join("Languages");
            world(web, move |web, context| {
                super::translate::start(web, context, target, fallback, folder, private)
            })
        }
        "screenshot" | "screenshotFull" | "screenshotFullPage" => {
            cdp(web, "Page.getLayoutMetrics", json!({}), |web, metrics| {
                let dimensions = &metrics["cssContentSize"];
                let w = dimensions["width"].as_f64().unwrap_or(0.);
                let h = dimensions["height"].as_f64().unwrap_or(0.);
                world(web, move |web, context| {
                    evaluate(
                        web,
                        context,
                        "devicePixelRatio".into(),
                        move |web, ratio| {
                            capture(
                                web,
                                Some(requests::clip(w, h, ratio.as_f64().unwrap_or(1.))?),
                            )
                        },
                    )
                })
            })
        }
        "screenshotVisible" => capture(web, None),
        "screenshotArea" => world(web, |web, context| {
            evaluate(web, context, include_str!("area.js").into(), |web, clip| {
                if clip.is_object() {
                    capture(web, Some(clip))
                } else {
                    Ok(())
                }
            })
        }),
        "savePage" => cdp(
            web,
            "Page.captureSnapshot",
            json!({"format":"mhtml"}),
            |web, mut snapshot| {
                let data = snapshot["data"].take();
                save_download(web, move || {
                    let data = data.as_str().ok_or("Couldn’t save this page")?;
                    native::save_as("Page.mhtml", data.as_bytes())
                });
                Ok(())
            },
        ),
        "print" => print(web).map_err(error),
        "pictureInPicture" | "mediaPlayPause" | "mediaPlay" | "mediaPause" | "mediaNext"
        | "mediaPrevious" => {
            let js = format!("({})({})", include_str!("media.js"), json!(cmd));
            // MediaSession action handlers live in the site's own JS world.
            evaluate(web, 0, js, |web, ok| {
                if ok == false {
                    say(web, "No available player on this page");
                }
                Ok(())
            })
        }
        _ => Err(format!("Unknown page command {cmd}")),
    }
}

pub(super) fn zap(web: &Web, sites: Option<crate::sites::Sites>) -> Result<()> {
    let url = url::Url::parse(&source(web).map_err(error)?).map_err(error)?;
    if !matches!(url.scheme(), "http" | "https") {
        return Err("Choose a website first".into());
    }
    let name = url.host_str().ok_or("This website has no host")?;
    let host = name.strip_prefix("www.").unwrap_or(name).to_owned();
    world(web, move |web, context| {
        evaluate(
            web,
            context,
            include_str!("zap.js").into(),
            move |web, picked| {
                let Some(selector) = picked.as_str().filter(|s| requests::valid_selector(s)) else {
                    return Ok(());
                };
                let Some(sites) = sites else {
                    say(web, "Hidden until this page reloads");
                    return Ok(());
                };
                let all = sites.service("sites.mods.list", &json!({}))?;
                let mut selectors = all
                    .as_array()
                    .and_then(|list| list.iter().find(|m| m["host"] == host))
                    .and_then(|m| m["zappedSelectors"].as_array())
                    .cloned()
                    .unwrap_or_default();
                if !selectors.iter().any(|s| s == selector) {
                    selectors.push(json!(selector));
                    sites.service(
                        "sites.mods.set",
                        &json!({"host":host,"zappedSelectors":selectors}),
                    )?;
                }
                say(web, "Element hidden on this site");
                Ok(())
            },
        )
    })
}

fn save_download(web: &Web, job: impl FnOnce() -> Result<bool> + Send + 'static) {
    let view = web.clone();
    let url = source(web).ok();
    background(job, move |result| {
        if url != source(&view).ok() {
            return;
        }
        match result {
            Ok(true) => say(&view, "File saved"),
            Ok(false) => {}
            Err(_) => say(&view, "The file couldn’t be saved"),
        }
    });
}

fn capture(web: &Web, clip: Option<Value>) -> Result<()> {
    let mut params = json!({"format":"png"});
    if let Some(clip) = clip {
        params["clip"] = clip;
        params["captureBeyondViewport"] = json!(true);
    }
    cdp(web, "Page.captureScreenshot", params, |web, mut reply| {
        let data = reply["data"].take();
        // Never place screenshot pixels in the source page.
        save_download(web, move || {
            let png = files::decode(&data)?;
            native::save_as(
                &chrono::Local::now()
                    .format("Screenshot %Y-%m-%d %H.%M.%S.png")
                    .to_string(),
                &png,
            )
        });
        Ok(())
    })
}

fn reader(core: &Core, web: &Web, context: i64, prefs: Value) {
    let (view, core) = (web.clone(), core.clone());
    let url = source(web).ok();
    let next = core.clone();
    background(
        move || core.ask("reader.script", json!({})),
        move |script| {
            if source(&view).ok() != url {
                return;
            }
            let Ok(Value::String(script)) = script else {
                say(&view, "Reader isn’t available right now");
                return;
            };
            let _ = evaluate(
                &view,
                context,
                format!("(async()=>{{\n{script}\n}})()"),
                move |web, article| {
                    if article["html"].as_str().is_none_or(str::is_empty) {
                        return Err("There’s no article to read on this page".into());
                    }
                    let view = web.clone();
                    background(
                        move || {
                            next.ask("reader.page",json!({"article":article,"theme":prefs["theme"],"font":prefs["font"],"size":prefs["size"].as_i64().unwrap_or(6)}))
                        },
                        move |html| {
                            if source(&view).ok() != url {
                                return;
                            }
                            if let Ok(Value::String(html)) = html {
                                let js =
                                    format!("({})({})", include_str!("reader.js"), json!(html));
                                let _ = evaluate(&view, context, js, ignore);
                            } else {
                                say(&view, "Couldn’t open Reader for this page");
                            }
                        },
                    );
                    Ok(())
                },
            );
        },
    );
}
