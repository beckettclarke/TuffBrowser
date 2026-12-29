use super::*;
use windows::core::BOOL;
use windows::{Foundation::Uri, System::Launcher};

// WebView2 must always be released, even if closing a tab drops a queued
// prompt without invoking its reply.
struct Deferred(ICoreWebView2Deferral);
impl Drop for Deferred {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.Complete();
        }
    }
}

fn describe(kind: COREWEBVIEW2_PERMISSION_KIND) -> Option<(&'static str, &'static str)> {
    Some(match kind {
        COREWEBVIEW2_PERMISSION_KIND_CAMERA => ("camera", "use your camera"),
        COREWEBVIEW2_PERMISSION_KIND_MICROPHONE => ("microphone", "use your microphone"),
        COREWEBVIEW2_PERMISSION_KIND_GEOLOCATION => ("geolocation", "know your location"),
        COREWEBVIEW2_PERMISSION_KIND_NOTIFICATIONS => ("notifications", "send you notifications"),
        COREWEBVIEW2_PERMISSION_KIND_CLIPBOARD_READ => ("clipboard", "see what you’ve copied"),
        COREWEBVIEW2_PERMISSION_KIND_MULTIPLE_AUTOMATIC_DOWNLOADS => {
            ("downloads", "download several files")
        }
        COREWEBVIEW2_PERMISSION_KIND_FILE_READ_WRITE => ("files", "change files you choose"),
        COREWEBVIEW2_PERMISSION_KIND_LOCAL_FONTS => ("fonts", "see your fonts"),
        COREWEBVIEW2_PERMISSION_KIND_MIDI_SYSTEM_EXCLUSIVE_MESSAGES => {
            ("midi", "control your MIDI devices")
        }
        COREWEBVIEW2_PERMISSION_KIND_WINDOW_MANAGEMENT => {
            ("windows", "place windows on your screens")
        }
        COREWEBVIEW2_PERMISSION_KIND_OTHER_SENSORS => ("sensors", "use your device’s sensors"),
        // LocalNetwork and LoopbackNetwork in SDK 1.0.4402.50, newer than the Rust bindings.
        COREWEBVIEW2_PERMISSION_KIND(14 | 15) => ("network", "connect to devices on your network"),
        _ => return None,
    })
}

fn answer(allow: bool) -> COREWEBVIEW2_PERMISSION_STATE {
    if allow {
        COREWEBVIEW2_PERMISSION_STATE_ALLOW
    } else {
        COREWEBVIEW2_PERMISSION_STATE_DENY
    }
}

// Keep WebView2's launch cancelled, otherwise it puts up a second dialog.
fn launch(url: &Url) -> Result<()> {
    let uri = Uri::CreateUri(&HSTRING::from(url.as_str()))?;
    if uri.SchemeName()?.to_string_lossy() == url.scheme() {
        drop(Launcher::LaunchUriAsync(&uri)?);
    }
    Ok(())
}

impl Page {
    fn ask(
        self: &Rc<Self>,
        prompt: &Prompt,
        card: Value,
        deferral: ICoreWebView2Deferral,
        reply: impl FnOnce(&Page, bool, Vec<String>) -> Result<()> + 'static,
    ) {
        let weak = Rc::downgrade(self);
        let document = self.document.get();
        let pending = Deferred(deferral);
        prompt(
            card,
            Box::new(move |accepted, values| {
                if let Some(page) = weak.upgrade()
                    && page.document.get() == document
                {
                    let _ = reply(&page, accepted, values);
                }
                drop(pending);
            }),
        );
    }

    pub(super) fn script_dialog(
        self: &Rc<Self>,
        args: ICoreWebView2ScriptDialogOpeningEventArgs,
        prompt: &Prompt,
    ) -> Result<()> {
        unsafe {
            let mut kind = COREWEBVIEW2_SCRIPT_DIALOG_KIND::default();
            args.Kind(&mut kind)?;
            let leave = kind == COREWEBVIEW2_SCRIPT_DIALOG_KIND_BEFOREUNLOAD;
            if self.blocked.get() {
                if leave {
                    args.Accept()?;
                }
                return Ok(());
            }
            let who = origin(&text(|v| args.Uri(v))?).unwrap_or_else(|| "This page".into());
            let input = kind == COREWEBVIEW2_SCRIPT_DIALOG_KIND_PROMPT;
            let mut card = if leave {
                json!({"title":"Leave this page?", "message":format!("Changes you made on {who} may not be saved."),"confirm":"Leave","cancel":"Stay","destructive":true})
            } else {
                self.dialogs.set(self.dialogs.get().saturating_add(1));
                let message = limited(&text(|v| args.Message(v))?);
                json!({"title":format!("{who} says"),"message":message,"confirm":"OK","fields":[]})
            };
            if input {
                let default = text(|v| args.DefaultText(v))?;
                card["fields"] = json!([{"label":"","value":default,"secure":false}]);
            }
            if kind == COREWEBVIEW2_SCRIPT_DIALOG_KIND_ALERT {
                card["cancel"] = Value::Null;
            }
            if self.dialogs.get() > 1 && !leave {
                card["checkbox"] = json!("Don’t let this page show more dialogs");
            }
            self.ask(prompt, card, args.GetDeferral()?, move |p, ok, values| {
                if !leave
                    && p.dialogs.get() > 1
                    && values.get(usize::from(input)).is_some_and(|s| s == "true")
                {
                    p.blocked.set(true);
                }
                if ok {
                    if input {
                        args.SetResultText(&HSTRING::from(
                            values.first().map(String::as_str).unwrap_or_default(),
                        ))?;
                    }
                    args.Accept()?;
                }
                Ok(())
            });
        }
        Ok(())
    }

    pub(super) fn permission(
        self: &Rc<Self>,
        args: ICoreWebView2PermissionRequestedEventArgs,
        sites: &Sites,
        prompt: &Prompt,
    ) -> Result<()> {
        unsafe {
            let args = args.cast::<ICoreWebView2PermissionRequestedEventArgs3>()?;
            args.SetSavesInProfile(false)?;
            args.SetHandled(true)?;
            args.SetState(COREWEBVIEW2_PERMISSION_STATE_DENY)?;
            let mut kind = COREWEBVIEW2_PERMISSION_KIND::default();
            args.PermissionKind(&mut kind)?;
            let Some(site) = origin(&text(|v| args.Uri(v))?) else {
                return Ok(());
            };
            if kind == COREWEBVIEW2_PERMISSION_KIND_AUTOPLAY {
                let top = text(|v| self.web.Source(v))?;
                let policy = sites.get(&top, "autoplay", self.private);
                return args.SetState(answer(
                    policy.as_deref().unwrap_or(sites.0.policy.get().autoplay) == "allow",
                ));
            }
            let Some((key, wants)) = describe(kind) else {
                // Chromium manages persistent storage without a user dialog.
                if kind.0 == 13 {
                    args.SetState(COREWEBVIEW2_PERMISSION_STATE_DEFAULT)?;
                }
                return Ok(());
            };
            if let Some(allow) = sites.decision(&site, key, self.private) {
                return args.SetState(answer(allow));
            }
            let sites = sites.clone();
            let remember = sites.0.policy.get().remember;
            let mut card = json!({"title":format!("{site} wants to {wants}"), "message":"","confirm":"Allow","cancel":"Don’t Allow"});
            if key != "notifications" {
                card["checkbox"] = json!(if self.private {
                    "Remember while Incognito is open"
                } else {
                    "Remember for this site"
                });
                card["checked"] = json!(remember);
            }
            self.ask(
                prompt,
                card,
                args.GetDeferral()?,
                move |page, allow, values| {
                    args.SetState(answer(allow))?;
                    if key == "notifications" || values.first().map_or(remember, |s| s == "true") {
                        let _ = sites.set(
                            &site,
                            key,
                            &json!(if allow { "allow" } else { "block" }),
                            page.private,
                        );
                    }
                    Ok(())
                },
            );
        }
        Ok(())
    }

    pub(super) fn open_app(
        self: &Rc<Self>,
        args: ICoreWebView2LaunchingExternalUriSchemeEventArgs,
        sites: &Sites,
        prompt: &Prompt,
    ) -> Result<()> {
        unsafe {
            args.SetCancel(true)?;
            let Ok(url) = Url::parse(&text(|v| args.Uri(v))?) else {
                return Ok(());
            };
            let scheme = url.scheme();
            if scheme.len() == 1
                || matches!(
                    scheme,
                    "http"
                        | "https"
                        | "file"
                        | "data"
                        | "javascript"
                        | "vbscript"
                        | "blob"
                        | "tuff"
                        | "about"
                        | "edge"
                        | "chrome"
                        | "chrome-extension"
                )
            {
                return Ok(());
            }
            let from = text(|v| args.InitiatingOrigin(v))?;
            let site = if from.is_empty() {
                origin(&text(|v| self.web.Source(v))?)
            } else {
                origin(&from)
            };
            let key = format!("app:{scheme}");
            let mut gesture = BOOL::default();
            args.IsUserInitiated(&mut gesture)?;
            if let Some(site) = &site
                && let Some(allow) = sites.decision(site, &key, self.private)
            {
                if !allow {
                    return Ok(());
                }
                if gesture.as_bool() {
                    return launch(&url);
                }
            }
            let who = site.as_deref().unwrap_or("This page");
            let mut card = json!({"title":"Open another app?", "message":format!("{who} wants to open a “{scheme}” link."), "confirm":"Open"});
            if site.is_some() {
                card["checkbox"] = json!(if self.private {
                    "Always while Incognito is open"
                } else {
                    "Always for this site"
                });
            }
            let sites = sites.clone();
            self.ask(
                prompt,
                card,
                args.GetDeferral()?,
                move |page, ok, values| {
                    if ok {
                        launch(&url)?;
                        if let Some(site) = site
                            && values.first().is_some_and(|s| s == "true")
                        {
                            let _ = sites.set(&site, &key, &json!("allow"), page.private);
                        }
                    }
                    Ok(())
                },
            );
        }
        Ok(())
    }
}
