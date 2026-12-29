//! Called on the UI thread with a WebView for the destination profile.
//! No WebView or COM object crosses into the backup worker.
use super::Cookie;
use serde_json::Value;
use std::{cell::RefCell, rc::Rc};
use webview2_com::{GetCookiesCompletedHandler, Microsoft::Web::WebView2::Win32::*, take_pwstr};
use windows::core::{BOOL, HSTRING, Interface, PWSTR, Result as WinResult, w};

fn text(get: impl FnOnce(*mut PWSTR) -> WinResult<()>) -> WinResult<String> {
    let mut value = PWSTR::null();
    get(&mut value)?;
    Ok(take_pwstr(value))
}

fn collect(list: ICoreWebView2CookieList) -> WinResult<Value> {
    let mut count = 0;
    let mut rows = Vec::new();
    unsafe {
        list.Count(&mut count)?;
        for index in 0..count {
            let cookie = list.GetValueAtIndex(index)?;
            let mut session = BOOL::default();
            let mut secure = BOOL::default();
            let mut http_only = BOOL::default();
            let mut kind = COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE;
            cookie.IsSession(&mut session)?;
            cookie.IsSecure(&mut secure)?;
            cookie.IsHttpOnly(&mut http_only)?;
            cookie.SameSite(&mut kind)?;
            let expires = if session.as_bool() {
                None
            } else {
                let mut seconds = 0.0;
                cookie.Expires(&mut seconds)?;
                Some(seconds)
            };
            rows.push(Cookie {
                name: text(|p| cookie.Name(p))?,
                value: text(|p| cookie.Value(p))?,
                domain: text(|p| cookie.Domain(p))?,
                path: text(|p| cookie.Path(p))?,
                expires,
                secure: secure.as_bool(),
                http_only: http_only.as_bool(),
                same_site: match kind {
                    COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX => Some("lax".into()),
                    COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT => Some("strict".into()),
                    _ => None,
                },
            });
        }
    }
    Ok(serde_json::json!(rows))
}

/// Report a single result including failures that occur before the request
/// could be queued. Never silently turn a failed read into an empty cookie jar.
pub fn read_cookies(web: &ICoreWebView2, callback: impl FnOnce(Result<Value, String>) + 'static) {
    let callback = Rc::new(RefCell::new(Some(callback)));
    let done = callback.clone();
    let handler = GetCookiesCompletedHandler::create(Box::new(move |status, list| {
        let result = match (status, list) {
            (Ok(()), Some(list)) => collect(list).map_err(|e| e.to_string()),
            _ => Err("The cookies of this profile couldn’t be read.".into()),
        };
        if let Some(callback) = done.take() {
            callback(result);
        }
        Ok(())
    }));
    let queued = unsafe {
        web.cast::<ICoreWebView2_2>()
            .and_then(|web| web.CookieManager())
            .and_then(|manager| manager.GetCookies(w!(""), &handler))
    };
    if let Err(e) = queued
        && let Some(callback) = callback.take()
    {
        callback(Err(e.to_string()));
    }
}

fn create(manager: &ICoreWebView2CookieManager, cookie: &Cookie) -> WinResult<ICoreWebView2Cookie> {
    unsafe {
        let result = manager.CreateCookie(
            &HSTRING::from(&cookie.name),
            &HSTRING::from(&cookie.value),
            &HSTRING::from(&cookie.domain),
            &HSTRING::from(&cookie.path),
        )?;
        result.SetIsSecure(cookie.secure)?;
        result.SetIsHttpOnly(cookie.http_only)?;
        if let Some(seconds) = cookie.expires {
            result.SetExpires(seconds)?;
        }
        let kind = match cookie
            .same_site
            .as_deref()
            .unwrap_or_default()
            .to_ascii_lowercase()
            .as_str()
        {
            "strict" => COREWEBVIEW2_COOKIE_SAME_SITE_KIND_STRICT,
            "lax" => COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX,
            _ if cookie.secure => COREWEBVIEW2_COOKIE_SAME_SITE_KIND_NONE,
            _ => COREWEBVIEW2_COOKIE_SAME_SITE_KIND_LAX,
        };
        result.SetSameSite(kind)?;
        Ok(result)
    }
}

/// Imports add to the existing profile. A restore replaces just this jar.
/// Construct the whole replacement first so a damaged file can't empty it.
pub fn write_cookies(web: &ICoreWebView2, cookies: &Value, replace: bool) -> Result<usize, String> {
    let rows: Vec<Cookie> =
        serde_json::from_value(cookies.clone()).map_err(|_| "The cookies couldn’t be read.")?;
    let manager = unsafe {
        web.cast::<ICoreWebView2_2>()
            .and_then(|web| web.CookieManager())
    }
    .map_err(|e| e.to_string())?;
    let mut prepared = Vec::new();
    for row in &rows {
        if [&row.name, &row.value, &row.domain, &row.path]
            .iter()
            .any(|s| s.contains('\0'))
        {
            if replace {
                return Err("The backup contains an invalid cookie.".into());
            }
            continue;
        }
        match create(&manager, row) {
            Ok(cookie) => prepared.push(cookie),
            Err(e) if replace => return Err(e.to_string()),
            Err(_) => continue,
        }
    }
    let mut count = 0;
    unsafe {
        if replace {
            manager.DeleteAllCookies().map_err(|e| e.to_string())?;
        }
        for cookie in prepared {
            match manager.AddOrUpdateCookie(&cookie) {
                Ok(()) => count += 1,
                Err(e) if replace => return Err(e.to_string()),
                Err(_) => continue,
            }
        }
    }
    Ok(count)
}
