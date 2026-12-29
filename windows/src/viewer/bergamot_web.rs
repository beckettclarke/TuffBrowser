//! Run the bundled engine in a private, extension-free profile. Only this
//! controller has virtual hosts for the engine and model files.
use super::{
    bergamot::Plan,
    files::{self, Result, error},
    host::source,
    translate::{eval, wait},
};
use std::sync::mpsc;
use webview2_com::{
    CreateCoreWebView2ControllerCompletedHandler, Microsoft::Web::WebView2::Win32::*,
    NavigationCompletedEventHandler, NavigationStartingEventHandler, take_pwstr,
};
use windows::{
    Win32::UI::WindowsAndMessaging::HWND_MESSAGE,
    core::{BOOL, HSTRING, Interface, PWSTR, Result as WinResult, w},
};

const INDEX: &str = "https://translator.tuff.invalid/index.html";

pub(super) struct Engine(ICoreWebView2Controller);

impl Drop for Engine {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.Close();
        }
    }
}

impl Engine {
    pub async fn open(page: &ICoreWebView2, plan: &Plan) -> Result<Self> {
        let (send, created) = mpsc::channel();
        let create = || -> WinResult<()> {
            unsafe {
                let env = page
                    .cast::<ICoreWebView2_2>()?
                    .Environment()?
                    .cast::<ICoreWebView2Environment10>()?;
                let options = env.CreateCoreWebView2ControllerOptions()?;
                options.SetProfileName(w!("Translator"))?;
                options.SetIsInPrivateModeEnabled(true)?;
                env.CreateCoreWebView2ControllerWithOptions(
                    HWND_MESSAGE,
                    &options,
                    &CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
                        move |status, controller| {
                            let _ = send.send(status.map(|_| controller.map(Self)));
                            Ok(())
                        },
                    )),
                )
            }
        };
        create().map_err(error)?;
        let engine = wait(created, 30)
            .await?
            .map_err(error)?
            .ok_or("Missing translator")?;
        let web = unsafe { engine.0.CoreWebView2() }.map_err(error)?;
        let root = files::pages()?.join("translate");
        let (send, loaded) = mpsc::channel();
        let navigate = || -> WinResult<()> {
            let mut token = 0;
            unsafe {
                engine.0.SetIsVisible(false)?;
                let settings = web.Settings()?;
                settings.SetAreHostObjectsAllowed(false)?;
                settings.SetIsWebMessageEnabled(false)?;
                settings.SetAreDevToolsEnabled(false)?;
                let mapping = web.cast::<ICoreWebView2_3>()?;
                mapping.SetVirtualHostNameToFolderMapping(
                    w!("translator.tuff.invalid"),
                    &HSTRING::from(root.as_os_str()),
                    COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_DENY_CORS,
                )?;
                mapping.SetVirtualHostNameToFolderMapping(
                    w!("languages.tuff.invalid"),
                    &HSTRING::from(plan.folder.as_os_str()),
                    COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_ALLOW,
                )?;
                web.add_NavigationStarting(
                    &NavigationStartingEventHandler::create(Box::new(|_, args| {
                        if let Some(args) = args {
                            let mut uri = PWSTR::null();
                            args.Uri(&mut uri)?;
                            if take_pwstr(uri) != INDEX {
                                args.SetCancel(true)?;
                            }
                        }
                        Ok(())
                    })),
                    &mut token,
                )?;
                web.add_NavigationCompleted(
                    &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                        let mut success = BOOL::default();
                        if let Some(args) = args {
                            args.IsSuccess(&mut success)?;
                        }
                        let _ = send.send(success.as_bool());
                        Ok(())
                    })),
                    &mut token,
                )?;
                web.Navigate(&HSTRING::from(INDEX))
            }
        };
        navigate().map_err(error)?;
        if !wait(loaded, 30).await?
            || source(&web).map_err(error)? != INDEX
            || eval(&web, 0, plan.load()).await? != true
        {
            return Err("The language couldn’t be loaded".into());
        }
        Ok(engine)
    }

    pub async fn translate(
        &self,
        plan: &Plan,
        batch: &[(i64, String)],
    ) -> Result<Vec<(i64, String)>> {
        let web = unsafe { self.0.CoreWebView2() }.map_err(error)?;
        if source(&web).map_err(error)? != INDEX {
            return Err("Translator closed".into());
        }
        let texts: Vec<_> = batch.iter().map(|(_, text)| text.as_str()).collect();
        let answers: Vec<String> =
            serde_json::from_value(eval(&web, 0, plan.translate(&texts)).await?).map_err(error)?;
        if answers.len() != batch.len() {
            return Err("Incomplete translation".into());
        }
        Ok(batch
            .iter()
            .zip(answers)
            .map(|((id, _), text)| (*id, text))
            .collect())
    }
}
