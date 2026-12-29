//! Debug builds only. `scripts/try.ps1` supplies TUFF_DEBUG_SCRIPT (lines or
//! semicolon-separated commands) and watches TUFF_DEBUG_LOG for a line "done".
//! The timer advances one command at a time. Never pump a nested message loop
//! while waiting for a page, a WebView callback or a PNG writer.
//!
//! `wait <seconds>`, `load`, `open <url>`, `go <url>`, `run <command ID>`,
//! `key <chord>`, `type <text>`, `js <expression>`, `eval <promise>`, `prompt yes|no`,
//! `menu`, `openmenu`, `pagemenu`, `click <button>`, `pick <item>`, `addspace`,
//! `mark <title>`, `folder <index> open|color|icon [value]`, `settings <page>`,
//! `scrollsettings <y>`, `set <JSON>`, `extension add|list|click|page [id] [path]`,
//! `snap|snapmenu|snapsettings|frames <file>`, `checkPanes`, `dump`, `state`, `quit`.
//! Set TUFF_SNAP=drawn to use WebView previews on a sleeping display.
#![cfg(any(windows, test))]

use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    env,
    fs::File,
    io::Write,
    path::Path,
    sync::mpsc::{Receiver, TryRecvError},
    time::{Duration, Instant},
};

#[cfg(windows)]
mod native;
mod picture;
#[cfg(test)]
mod tests;

type Reply = Result<String, String>;

enum Pending {
    Delay(Instant),
    Load(Instant),
    Callback(Instant, Receiver<Reply>),
}

#[derive(Debug, PartialEq)]
enum Step {
    Host(Value),
    JavaScript(String),
    Evaluate(String),
    Chrome(String),
    Snapshot(String),
}

#[derive(Default)]
pub struct DebugScript {
    lines: VecDeque<String>,
    settings: VecDeque<Value>,
    log: Option<File>,
    pending: Option<Pending>,
    active: bool,
    #[cfg(windows)]
    views: Option<native::Views>,
}

impl DebugScript {
    pub fn new() -> Self {
        let Ok(script) = env::var("TUFF_DEBUG_SCRIPT") else {
            return Self::default();
        };
        if script.is_empty() {
            return Self::default();
        }
        let log = env::var_os("TUFF_DEBUG_LOG")
            .filter(|p| !p.is_empty())
            .and_then(|path| {
                File::create(&path)
                    .inspect_err(|e| eprintln!("script: FAILED: {path:?}: {e}"))
                    .ok()
            });
        Self::start(&script, log)
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    fn start(script: &str, log: Option<File>) -> Self {
        Self {
            lines: script
                .trim_start_matches('\u{feff}')
                .split(['\n', ';'])
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .collect(),
            log,
            active: true,
            ..Self::default()
        }
    }

    pub(crate) fn say(&mut self, message: &str) {
        // A multi-line page title or script result mustn't end try.ps1 early.
        let line = message.replace('\r', "\\r").replace('\n', "\\n");
        eprintln!("script: {line}");
        if let Some(log) = &mut self.log
            && let Err(error) = writeln!(log, "{line}")
        {
            eprintln!("script: FAILED: {error}");
            self.log = None;
        }
    }

    fn ready(&mut self, now: Instant, has_page: bool, state: &Value) -> bool {
        match &self.pending {
            None => return true,
            Some(Pending::Delay(until)) if now < *until => return false,
            Some(Pending::Delay(_)) => {}
            Some(Pending::Load(start)) => {
                let elapsed = now.duration_since(*start);
                let tab = selected(state);
                // Allow navigation to start before trusting a previous idle state.
                if elapsed < Duration::from_millis(500) {
                    return false;
                }
                let url = text(&tab["url"]);
                if let Some(reason) = tab["failed"].as_str() {
                    self.say(&format!("FAILED: {url}: {reason}"));
                } else if has_page && tab["loading"] == false {
                    self.say(&format!(
                        "loaded in {} ms {url} “{}”",
                        elapsed.as_millis(),
                        text(&tab["title"])
                    ));
                } else if elapsed < Duration::from_secs(30) {
                    return false;
                } else {
                    self.say(&format!("FAILED: load timed out after 30 s {url}"));
                }
            }
            Some(Pending::Callback(deadline, rx)) => match rx.try_recv() {
                Ok(Ok(output)) => self.say(&output),
                Ok(Err(error)) => self.say(&format!("FAILED: {error}")),
                Err(TryRecvError::Empty) if now < *deadline => return false,
                Err(TryRecvError::Empty) => self.say("FAILED: timed out waiting for a reply"),
                Err(TryRecvError::Disconnected) => self.say("FAILED: operation cancelled"),
            },
        }
        self.pending = None;
        true
    }

    fn advance(&mut self, now: Instant, has_page: bool, state: &Value) -> Option<Step> {
        if !self.active || !self.ready(now, has_page, state) {
            return None;
        }
        if let Some(action) = self.settings.pop_front() {
            return Some(Step::Host(action));
        }
        let Some(line) = self.lines.pop_front() else {
            self.active = false;
            self.say("done");
            self.log = None;
            return None;
        };
        self.say(&format!("> {line}"));
        match self.command(&line, now, state) {
            Ok(step) => step,
            Err(error) => {
                self.say(&format!("FAILED: {error}"));
                None
            }
        }
    }

    fn command(&mut self, line: &str, now: Instant, state: &Value) -> Result<Option<Step>, String> {
        let (command, rest) = parts(line);
        let argument = || {
            if rest.is_empty() {
                Err(format!("missing argument to {command}"))
            } else {
                Ok(rest)
            }
        };
        let action = match command {
            "wait" => {
                let delay = rest.parse::<f64>().ok()
                    .and_then(|n| Duration::try_from_secs_f64(n).ok())
                    .and_then(|d| now.checked_add(d)).ok_or("invalid delay")?;
                self.pending = Some(Pending::Delay(delay));
                return Ok(None);
            }
            "load" => {
                self.pending = Some(Pending::Load(now));
                return Ok(None);
            }
            "open" | "go" => json!({"cmd":command,"url":argument()?}),
            "key" => json!({"cmd":"key","keys":argument()?}),
            "type" => json!({"cmd":"type","text":rest}),
            "prompt" if matches!(rest, "yes" | "no") => {
                if let Some(title) = state["prompt"]["title"].as_str() {
                    self.say(title);
                }
                json!({"cmd":"promptResult","accepted":rest=="yes","values":[]})
            }
            "prompt" => return Err("expected prompt yes or prompt no".into()),
            "run" => json!({"cmd":argument()?}),
            "menu" => {
                self.lines.push_front("openmenu".into());
                self.pending = Some(Pending::Delay(now + Duration::from_millis(300)));
                json!({"cmd":"menu"})
            }
            "openmenu" => return Ok(Some(Step::Chrome(
                "Array.from(document.querySelectorAll('#menu button span'), el => el.textContent).join(' | ')".into()
            ))),
            "click" | "pick" => {
                let name = json!(argument()?);
                let selector = if command == "pick" { "#menu button" } else { "button" };
                return Ok(Some(Step::Chrome(format!(r#"(() => {{
                    const button = Array.from(document.querySelectorAll('{selector}')).reverse().find(el =>
                        !el.disabled && el.getClientRects().length && !el.closest('[inert]') &&
                        (el.getAttribute('aria-label') || el.title || el.innerText).trim().startsWith({name}));
                    if (!button) throw Error('no such button');
                    button.click();
                }})()"#))));
            }
            "checkPanes" | "quit" => json!({"cmd":command}),
            "pagemenu" => json!({"cmd":"pageMenu"}),
            "addspace" => json!({"cmd":"newSpace"}),
            "settings" => json!({"cmd":"settings","page":rest}),
            "set" => {
                let update: Value = serde_json::from_str(rest).map_err(|e| e.to_string())?;
                let groups = update.as_object().ok_or("expected a settings object")?;
                if groups.values().any(|v| !v.is_object()) {
                    return Err("expected a settings group".into());
                }
                for (group, fields) in groups {
                    if group == "windowsShortcuts" {
                        self.settings.push_back(json!({"cmd":"setting","path":[group],"value":fields}));
                    } else if let Some(fields) = fields.as_object() {
                        for (key, value) in fields {
                            self.settings.push_back(json!({"cmd":"setting","path":[group,key],"value":value}));
                        }
                    }
                }
                return Ok(self.settings.pop_front().map(Step::Host));
            }
            "extension" => return self.extension(rest, state),
            "js" => return Ok(Some(Step::JavaScript(argument()?.into()))),
            "eval" => return Ok(Some(Step::Evaluate(argument()?.into()))),
            "scrollsettings" => {
                let n = rest.parse::<i32>().map_err(|_|"invalid scroll position")?;
                return Ok(Some(Step::JavaScript(format!("document.querySelector('main').scrollTop={n}"))));
            }
            "mark" => {
                let tab = items(&state["tabs"]).iter().find(|t| t["customTitle"]==rest || t["title"]==rest)
                    .ok_or("no such tab")?;
                json!({"cmd":"select","id":tab["id"],"ctrl":true})
            }
            "folder" => {
                let (index, operation) = parts(rest);
                let folder = index.parse::<usize>().ok().and_then(|i|items(&state["folders"]).get(i)).ok_or("no such folder")?;
                match parts(operation) {
                    ("open", _) => json!({"cmd":"toggleFolder","id":folder["id"]}),
                    (key @ ("icon"|"color"), value) if !value.is_empty() =>
                        json!({"cmd":"renameFolder","id":folder["id"],(key):value}),
                    _ => return Err("expected folder index and open, icon or color".into()),
                }
            }
            "frames" => {
                let path = Path::new(argument()?);
                for i in (0..8).rev() {
                    self.lines.push_front(format!("snap {}", path.with_extension(format!("{i}.png")).display()));
                }
                return Ok(None);
            }
            "snap" | "snapsettings" | "snapmenu" => return Ok(Some(Step::Snapshot(argument()?.into()))),
            "dump" => {
                let mut session = json!({});
                for key in ["tabs", "selected", "spaces", "profiles", "folders", "split", "currentSpace", "sidebarVisible"] {
                    if let Some(value) = state.get(key) {
                        session[key] = value.clone();
                    }
                }
                self.say(&session.to_string());
                return Ok(None);
            }
            "state" => {
                self.say(&selected(state).to_string());
                return Ok(None);
            }
            _ => return Err(format!("no such command: {command}")),
        };
        Ok(Some(Step::Host(action)))
    }

    fn extension(&mut self, rest: &str, state: &Value) -> Result<Option<Step>, String> {
        let (what, target) = parts(rest);
        let extensions = items(&state["extensions"]);
        let action = match what {
            "" | "list" => {
                for ext in extensions {
                    let off = if ext["enabled"] == false { " off" } else { "" };
                    self.say(&format!(
                        "{} {} {}{off}",
                        text(&ext["id"]),
                        text(&ext["name"]),
                        text(&ext["version"])
                    ));
                }
                return Ok(None);
            }
            _ if target.is_empty() => return Err("missing extension ID or name".into()),
            "add" => json!({"cmd":"extensionAdd","url":target}),
            "click" | "page" => {
                let (name, path) = if what == "page" {
                    parts(target)
                } else {
                    (target, "")
                };
                let needle = name.replace(' ', "").to_lowercase();
                let ext = extensions
                    .iter()
                    .find(|e| e["id"] == name)
                    .or_else(|| {
                        extensions.iter().find(|e| {
                            text(&e["name"])
                                .replace(' ', "")
                                .to_lowercase()
                                .contains(&needle)
                        })
                    })
                    .ok_or_else(|| format!("no such extension: {name}"))?;
                let id = text(&ext["id"]);
                if what == "click" {
                    json!({"cmd":"extension","id":id})
                } else {
                    json!({"cmd":"open","url":format!("chrome-extension://{id}/{path}")})
                }
            }
            _ => return Err(format!("no such extension command: {what}")),
        };
        Ok(Some(Step::Host(action)))
    }
}

// Runtime.evaluate distinguishes script exceptions from a real null result.
fn script_result(output: &str) -> Reply {
    let response: Value = serde_json::from_str(output).map_err(|e| e.to_string())?;
    if let Some(error) = response
        .get("exceptionDetails")
        .or_else(|| response.get("error"))
    {
        return Err(error.to_string());
    }
    let result = response.get("result").ok_or("missing JavaScript result")?;
    Ok(result
        .get("value")
        .or_else(|| result.get("description"))
        .unwrap_or(&Value::Null)
        .to_string())
}

fn parts(line: &str) -> (&str, &str) {
    line.split_once(char::is_whitespace)
        .map_or((line, ""), |(cmd, rest)| (cmd, rest.trim_start()))
}

fn text(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

fn items(value: &Value) -> &[Value] {
    value.as_array().map_or(&[], Vec::as_slice)
}

fn selected(state: &Value) -> &Value {
    items(&state["tabs"])
        .iter()
        .find(|tab| tab["id"] == state["selected"])
        .unwrap_or(&Value::Null)
}
