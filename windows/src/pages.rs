//! Tuff's built-in pages. Only an internal WebView may send these messages. The host
//! checks the sender, handles UI actions and confirms destructive changes before dispatch.
use crate::core::Core;
use serde_json::{Value, json};
use url::Url;

mod bookmarks;
mod history;
mod internal;
mod search;

pub use bookmarks::{add_bookmark, bookmark_urls, bookmarks};
pub use internal::html;
pub use search::{resolve, suggestions};

const INTERNAL: [(&str, &str); 4] = [
    ("history", "History"),
    ("bookmarks", "Bookmarks"),
    ("downloads", "Downloads"),
    ("settings", "Settings"),
];

type Reply = Result<Value, String>;

/// A page never gets to choose the profile for a request.
struct Profile<'a> {
    id: &'a str,
    ask: &'a dyn Fn(&str, Value) -> Reply,
}

impl Profile<'_> {
    fn call(&self, method: &str, mut params: Value) -> Reply {
        params["profile"] = json!(self.id);
        (self.ask)(method, params)
    }
}

/// Capture only the window state this command needs before handing it to a worker.
pub struct Request {
    profile: String,
    body: Value,
    history: history::Snapshot,
}

impl Request {
    pub fn new(profile: String, settings: &Value, archived: &[Value], mut message: Value) -> Self {
        let body = if message.get("cmd").is_some() {
            message
        } else {
            message.get_mut("body").map(Value::take).unwrap_or_default()
        };
        let history = history::Snapshot::new(text(&body["cmd"]), &profile, settings, archived);
        Self {
            profile,
            body,
            history,
        }
    }

    pub fn answer(self, core: &Core) -> Reply {
        self.run(&|method, params| core.ask(method, params))
    }

    fn run(self, ask: &dyn Fn(&str, Value) -> Reply) -> Reply {
        let profile = Profile {
            id: &self.profile,
            ask,
        };
        let cmd = text(&self.body["cmd"]);
        if cmd.starts_with("bm.") {
            profile.bookmark_command(cmd, &self.body)
        } else {
            profile.history_command(self.history, cmd, &self.body)
        }
    }
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

fn array(value: &Value) -> &[Value] {
    value.as_array().map(Vec::as_slice).unwrap_or_default()
}

fn web_page(address: &str) -> bool {
    Url::parse(address).is_ok_and(|url| matches!(url.scheme(), "http" | "https" | "file"))
}

fn icon_host(address: &str) -> String {
    Url::parse(address)
        .ok()
        .and_then(|url| url.host_str().map(str::to_ascii_lowercase))
        .unwrap_or_default()
}

fn display_host(address: &str) -> String {
    let Ok(url) = Url::parse(address) else {
        return address.to_owned();
    };
    if url.scheme() == "file" {
        return url
            .to_file_path()
            .ok()
            .and_then(|path| {
                path.file_name()
                    .map(|name| name.to_string_lossy().into_owned())
            })
            .unwrap_or_else(|| address.to_owned());
    }
    let Some(host) = url.host_str() else {
        return address.to_owned();
    };
    if url.scheme() == "tuff" {
        return INTERNAL
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case(host))
            .map_or(address, |(_, title)| *title)
            .to_owned();
    }
    host.strip_prefix("www.")
        .filter(|rest| rest.contains('.'))
        .unwrap_or(host)
        .to_owned()
}

#[cfg(test)]
mod tests;
