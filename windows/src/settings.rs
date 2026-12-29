//! Settings on disk use the Mac's field names. Preserve fields from other
//! versions and platforms, but only send the Windows controls to WebView2.
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    sync::LazyLock,
};

mod pages;
#[cfg(test)]
mod tests;

static DEFAULTS: LazyLock<Value> = LazyLock::new(|| {
    serde_json::from_str(include_str!("settings/defaults.json")).expect("built-in defaults")
});

pub fn defaults() -> Value {
    DEFAULTS.clone()
}

fn valid_text(key: &str, text: &str) -> Option<String> {
    let choices = match key {
        "layout" | "incognitoLayout" => "vertical horizontal",
        "style" => "glass vibrancy solid seamless",
        "appearance" | "pageAppearance" => "auto light dark",
        "loadingBackdrop" => "blank clear color logoGlow logoShimmer logoFill logoBreathe",
        "loadingIndicator" => "spinner bar edge",
        "animationSpeed" => "relaxed normal snappy",
        "animationBounce" => "smooth normal bouncy",
        "searchEngine" => "google duckduckgo bing brave ecosia kagi startpage perplexity custom",
        "sidebarSide" => "left right",
        "newTabPosition" => "top bottom",
        "afterClose" => "below above recent",
        "horizontalFolderStyle" => "dropdown sideways",
        "horizontalTabOverflow" => "scroll shrink",
        "autoplay" => "allow muted never",
        "translationFallback" => "ask download google",
        "userAgent" => "safari chrome firefox custom macSafari",
        "markupStyle" => "Highlight Underline StrikeOut",
        "markupColor" => "yellow green blue pink purple",
        "tintHex" | "loadingColorHex" => {
            let hex = text.strip_prefix('#').unwrap_or(text);
            return (hex.len() == 6 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
                .then(|| format!("#{}", hex.to_ascii_uppercase()));
        }
        _ => {
            return (text.len() <= 32768 && !text.chars().any(char::is_control))
                .then(|| text.to_owned());
        }
    };
    let text = match (key, text) {
        ("animationSpeed", "slow") => "relaxed",
        ("animationSpeed", "fast") => "snappy",
        _ => text,
    };
    choices
        .split_whitespace()
        .find(|v| v.eq_ignore_ascii_case(text))
        .map(str::to_owned)
}

fn clean(key: &str, value: &Value, default: &Value) -> Option<Value> {
    match default {
        Value::Bool(_) => value.as_bool().map(Value::Bool),
        Value::String(_) => valid_text(key, value.as_str()?).map(Value::String),
        Value::Number(_) => {
            let n = value.as_f64()?;
            let (low, high) = match key {
                "tintOpacity" => (0.2, 1.),
                "grain" | "sheen" => (0., 1.),
                "cardRadius" => (0., 24.),
                "cardInset" => (0., 20.),
                "sidebarWidth" => (200., 420.),
                "sidePanelWidth" => (260., 640.),
                "defaultZoom" => (0.25, 5.),
                "minimumFontSize" => (0., 72.),
                "inspectorShare" => (0.1, 0.9),
                "sleepAfterMinutes" | "closeIdleAfterHours" => {
                    return Some(json!(n.clamp(0., i32::MAX as f64) as i32));
                }
                _ => (0., 100.),
            };
            Some(if (low..=high).contains(&n) {
                value.clone()
            } else {
                json!(n.clamp(low, high))
            })
        }
        Value::Array(_) => {
            let mut seen = HashSet::new();
            let mut items = Vec::new();
            for item in value.as_array()? {
                if key == "speechMicrophones" {
                    if let (Some(id), Some(_)) = (item["id"].as_str(), item["name"].as_str())
                        && !id.is_empty()
                        && seen.insert(id.to_owned())
                    {
                        items.push(item.clone());
                    }
                } else if let Some(text) = item.as_str() {
                    let text = text.trim().to_ascii_lowercase();
                    if !text.is_empty()
                        && text.len() <= 253
                        && text
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b".-_:[]".contains(&b))
                        && seen.insert(text.clone())
                    {
                        items.push(Value::String(text));
                    }
                }
            }
            Some(Value::Array(items))
        }
        _ => None,
    }
}

pub fn normalize(mut raw: Value) -> Value {
    if !raw.is_object() {
        return defaults();
    }
    // Before these choices existed, appearance applied to websites only,
    // and typing a custom user agent was enough to enable it.
    if raw["theme"].is_object() && raw["theme"].get("pageAppearance").is_none() {
        raw["theme"]["pageAppearance"] = raw["theme"]["appearance"].take();
    }
    if raw["advanced"].get("userAgent").is_none()
        && raw["advanced"]["customUserAgent"]
            .as_str()
            .is_some_and(|s| !s.is_empty() && valid_text("customUserAgent", s).is_some())
    {
        raw["advanced"]["userAgent"] = json!("custom");
    }
    for (name, group) in DEFAULTS.as_object().unwrap() {
        if !raw[name].is_object() {
            raw[name] = group.clone();
            continue;
        }
        for (key, default) in group.as_object().unwrap() {
            raw[name][key] =
                clean(key, &raw[name][key], default).unwrap_or_else(|| default.clone());
        }
    }
    raw["windowsShortcuts"]
        .as_object_mut()
        .unwrap()
        .retain(|id, value| {
            !COMMANDS.iter().any(|c| &c.id == id)
                || value
                    .as_str()
                    .is_some_and(|keys| keys.is_empty() || normalize_keys(keys).is_some())
        });
    raw
}

#[derive(Deserialize)]
struct Command {
    id: String,
    title: String,
    group: String,
    symbol: String,
    keys: String,
    #[serde(default)]
    also: Vec<String>,
    #[serde(default)]
    reserved: bool,
}

static COMMANDS: LazyLock<Vec<Command>> = LazyLock::new(|| {
    serde_json::from_str(include_str!("settings/commands.json")).expect("built-in commands")
});

fn normalize_keys(keys: &str) -> Option<String> {
    if keys.len() > 64 {
        return None;
    }
    let keys = keys.trim();
    let plus = keys.ends_with("++");
    let mut parts = keys
        .strip_suffix("++")
        .unwrap_or(keys)
        .split('+')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>();
    let key = if plus { "=" } else { parts.pop()? };
    if key.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return None;
    }
    let mut result = String::new();
    for modifier in ["Ctrl", "Alt", "Shift"] {
        if parts.iter().any(|m| m.eq_ignore_ascii_case(modifier)) {
            result.push_str(modifier);
            result.push('+');
            parts.retain(|m| !m.eq_ignore_ascii_case(modifier));
        }
    }
    if !parts.is_empty() {
        return None;
    }
    result.push_str(&key.to_ascii_uppercase());
    Some(result)
}

// A custom binding replaces all the command's aliases. Giving a default
// shortcut to another command leaves its other aliases available.
static BINDINGS: LazyLock<HashMap<String, &'static str>> = LazyLock::new(|| {
    COMMANDS
        .iter()
        .flat_map(|c| {
            std::iter::once(&c.keys)
                .chain(&c.also)
                .filter_map(|k| normalize_keys(k).map(|key| (key, c.id.as_str())))
        })
        .collect()
});

/// Ctrl-click opens a link in another tab. Shift reverses the user's choice.
pub fn background_link(settings: &Value, action: &Value) -> bool {
    if action["ctrl"] == true {
        (action["shift"] == true) == (settings["tabs"]["foregroundLinks"] == true)
    } else {
        action["background"] == true
    }
}

pub fn shortcut(settings: &Value, keys: &str) -> Option<String> {
    let key = normalize_keys(keys)?;
    let changes = &settings["windowsShortcuts"];
    if let Some(map) = changes.as_object() {
        for (id, binding) in map.iter().rev() {
            if binding.as_str().and_then(normalize_keys).as_ref() == Some(&key)
                && COMMANDS.iter().any(|c| c.id == *id)
            {
                return Some(id.clone());
            }
        }
    }
    let id = *BINDINGS.get(&key)?;
    changes
        .get(id)
        .and_then(Value::as_str)
        .is_none()
        .then(|| id.to_owned())
}

pub fn commands(settings: &Value) -> Value {
    let changes = &settings["windowsShortcuts"];
    let mut result = Vec::with_capacity(COMMANDS.len());
    for c in COMMANDS.iter() {
        let mut bindings = match changes[&c.id].as_str() {
            Some(own) => vec![own],
            None => std::iter::once(c.keys.as_str())
                .chain(c.also.iter().map(String::as_str))
                .collect(),
        };
        bindings.retain(|key| shortcut(settings, key).as_ref() == Some(&c.id));
        result.push(json!({
            "id":c.id, "title":c.title, "group":c.group, "symbol":c.symbol,
            "keys":bindings.first().copied().unwrap_or(""), "also":bindings.get(1..).unwrap_or_default(),
            "reserved":c.reserved, "defaultKeys":c.keys, "defaultAlso":c.also
        }));
    }
    Value::Array(result)
}

// Exclude unknown groups and fields (there may be private or very large
// data in a settings export). Escape '<' even inside a JSON script block.
fn document_state(settings: &Value, page: &str) -> String {
    let mut current = defaults();
    let mut omitted = Vec::new();
    for (name, fields) in DEFAULTS.as_object().unwrap() {
        for (field, default) in fields.as_object().unwrap() {
            let Some(value) = settings[name].get(field) else {
                continue;
            };
            // Keep large lists on disk. An omitted list must not be edited
            // through a truncated view. Only the host needs microphone IDs.
            if field == "speechMicrophones" || (value.is_array() && value.to_string().len() > 32768)
            {
                if value != default {
                    omitted.push(field);
                }
                continue;
            }
            if let Some(value) = clean(field, value, default) {
                current[name][field] = value;
            }
        }
    }
    for c in COMMANDS.iter() {
        if let Some(keys) = settings["windowsShortcuts"][&c.id]
            .as_str()
            .filter(|k| k.len() <= 64)
        {
            current["windowsShortcuts"][&c.id] = json!(keys);
        }
    }
    let page = if page.len() <= 4096 { page } else { "general" };
    json!({"current":current,"defaults":*DEFAULTS,"page":page,"omitted":omitted})
        .to_string()
        .replace('<', r"\u003c")
}

pub fn html(settings: &Value, page: &str) -> String {
    let nonce = uuid::Uuid::new_v4().simple().to_string();
    let state = document_state(settings, page);
    let (sidebar, content) = pages::render();
    let styles = include_str!("settings/style.css");
    let index = include_str!("settings/search.json");
    let commands = include_str!("settings/commands.json");
    let ui = include_str!("settings/ui.js");
    let services = include_str!("settings/services.js");
    let backup = include_str!("settings/backup.js");
    let extensions = include_str!("settings/extensions.js");
    format!(
        r#"<!doctype html><html lang="en"><head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-{nonce}'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; object-src 'none'">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Tuff Settings</title><style>{styles}</style></head>
<body>
<aside><header>{logo}<strong>Settings</strong></header>
<div class="search"><input id="query" type="search" placeholder="Search settings" aria-label="Search settings" autocomplete="off"><kbd>Ctrl F</kbd></div>
<nav aria-label="Settings">{sidebar}</nav><div id="results" hidden></div></aside>
<main tabindex="-1">{content}</main>
<dialog aria-labelledby="dialog-title"></dialog><div id="notice" role="status" hidden></div>
<script type="application/json" id="initial">{state}</script>
<script nonce="{nonce}">(() => {{
"use strict";
const index = {index}, commands = {commands};
{ui}
{services}
{backup}
{extensions}
start();
}})();</script></body></html>"#,
        logo = pages::LOGO
    )
}

/// Import choices while keeping the local usage reporting preference.
pub fn merge(mut current: Value, incoming: Value) -> Option<Value> {
    if !incoming["theme"].is_object() {
        return None;
    }
    let Value::Object(given) = incoming else {
        return None;
    };
    let sharing = current["privacy"]["shareUsageStats"] == true;
    let merged = current.as_object_mut()?;
    for (name, value) in given {
        if name != "windowsShortcuts"
            && let (Some(Value::Object(group)), Value::Object(updates)) =
                (merged.get_mut(&name), &value)
        {
            group.extend(updates.clone());
        } else {
            merged.insert(name, value);
        }
    }
    let mut current = normalize(current);
    current["privacy"]["shareUsageStats"] = json!(sharing);
    Some(current)
}
