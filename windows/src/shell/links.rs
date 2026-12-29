//! Ordered link routes, shared with the existing Windows and Mac files.
use super::*;
use regex::Regex;
use std::sync::Mutex;

fn glob(pattern: &str, value: &str) -> bool {
    let pattern = regex::escape(pattern)
        .replace(r"\*", ".*")
        .replace(r"\?", ".");
    Regex::new(&format!(r"\A{pattern}\z")).is_ok_and(|re| re.is_match(value))
}

fn path_text(path: &str) -> String {
    // Decode only percent escapes. A plus in a path is a literal plus.
    let mut result = Vec::with_capacity(path.len());
    let mut bytes = path.as_bytes();
    while let Some((&b, rest)) = bytes.split_first() {
        if b == b'%'
            && rest.len() >= 2
            && let (Some(hi), Some(lo)) = (
                (rest[0] as char).to_digit(16),
                (rest[1] as char).to_digit(16),
            )
        {
            result.push((hi * 16 + lo) as u8);
            bytes = &rest[2..];
            continue;
        }
        result.push(b);
        bytes = rest;
    }
    String::from_utf8_lossy(&result).to_lowercase()
}

fn matches(pattern: &str, url: &Url) -> bool {
    let lower = pattern.trim().to_lowercase();
    let pattern = lower.split_once("://").map_or(lower.as_str(), |(_, p)| p);
    let (site, path) = pattern.split_once('/').unwrap_or((pattern, ""));
    let site = site.strip_prefix("*.").unwrap_or(site);
    let host = url.host_str().unwrap_or_default();
    let same = if site.contains(['*', '?']) {
        glob(site, host)
    } else {
        let site = url::Host::parse(site)
            .map(|h| h.to_string())
            .unwrap_or_else(|_| site.into());
        host == site || host.strip_suffix(&site).is_some_and(|p| p.ends_with('.'))
    };
    if !same || matches!(path, "" | "*") {
        return same;
    }
    let wanted = format!("/{path}");
    let path = path_text(url.path());
    if wanted.contains(['*', '?']) {
        return glob(&wanted, &path);
    }
    let wanted = wanted.trim_end_matches('/');
    path == wanted
        || path
            .strip_prefix(wanted)
            .is_some_and(|rest| rest.starts_with('/'))
}

fn find(rules: &[Value], url: &str, names: &[String]) -> Option<String> {
    let url = website(url)?;
    rules.iter().find_map(|rule| {
        let app = text(&rule["sourceApp"]);
        let host = text(&rule["hostPattern"]);
        if rule["enabled"] == false || (app.is_none() && host.is_none()) {
            return None;
        }
        if let Some(app) = app {
            let app = app.to_lowercase();
            if !names.iter().any(|n| n.to_lowercase().contains(&app)) {
                return None;
            }
        }
        if host.is_some_and(|p| !matches(p, &url)) {
            return None;
        }
        guid(&rule["spaceID"]).ok()
    })
}

/// Only the host supplies an executable path. The settings rule tester supplies
/// a display name, which must never be opened as a file.
pub fn destination(data: &Path, url: &str, sender: Option<&str>) -> Option<String> {
    let rules = read(&data.join("link-routes.json"), Value::Null).ok()?;
    let rules = items(&rules);
    if rules.is_empty() {
        return None;
    }
    let mut names = vec![];
    if let Some(path) = sender
        && rules
            .iter()
            .any(|r| r["enabled"] != false && text(&r["sourceApp"]).is_some())
    {
        names.push(path.rsplit(['/', '\\']).next()?.to_owned());
        #[cfg(windows)]
        if let Some(description) = native::description(Path::new(path)) {
            names.push(description);
        }
    }
    find(rules, url, &names)
}

pub(super) fn service(data: &Path, method: &str, params: &Value) -> Answer {
    #[cfg(windows)]
    if method == "links.apps" {
        return Ok(native::apps());
    }
    static EDIT: Mutex<()> = Mutex::new(());
    let _edit = EDIT.lock().map_err(error)?;
    let file = data.join("link-routes.json");
    let mut value = read(&file, json!([]))?;
    let rules = value.as_array_mut().ok_or("Invalid link routes file")?;
    match method {
        "links.list" => return Ok(value),
        "links.match" => {
            let sender = text(&params["sender"]).map(str::to_owned);
            let typed = text(&params["url"]).unwrap_or("example.com/");
            let url = if typed.contains("://") {
                typed.to_owned()
            } else {
                format!("https://{typed}")
            };
            return Ok(json!(find(rules, &url, sender.as_slice())));
        }
        "links.save" => {
            let id = if params["id"].is_null() {
                Uuid::new_v4().to_string().to_ascii_uppercase()
            } else {
                guid(&params["id"])?
            };
            let app = text(&params["sourceApp"]).unwrap_or_default();
            let host = text(&params["hostPattern"]).unwrap_or_default();
            if app.is_empty() && host.is_empty() {
                return Err("Enter an app or a site.".into());
            }
            let space = guid(params.get("spaceID").unwrap_or(&params["spaceId"]))?;
            let rule = json!({"id":id,"sourceApp":app,"hostPattern":host,"spaceID":space,"enabled":params["enabled"].as_bool().unwrap_or(true)});
            if let Some(old) = rules
                .iter_mut()
                .find(|r| guid(&r["id"]).ok().as_ref() == Some(&id))
            {
                *old = rule;
            } else {
                rules.push(rule);
            }
        }
        "links.remove" | "links.move" => {
            let id = guid(&params["id"])?;
            let i = rules
                .iter()
                .position(|r| guid(&r["id"]).ok().as_ref() == Some(&id))
                .ok_or("Unknown link rule")?;
            if method == "links.remove" {
                rules.remove(i);
            } else {
                let by = params["by"]
                    .as_i64()
                    .filter(|n| matches!(n, -1 | 1))
                    .ok_or("Choose a direction")?;
                if let Some(to) = i
                    .checked_add_signed(by as isize)
                    .filter(|to| *to < rules.len())
                {
                    rules.swap(i, to);
                }
            }
        }
        _ => return Err("Unsupported link service".into()),
    }
    save(&file, &value)?;
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn domain_and_path_boundaries() {
        for (pattern, url, expected) in [
            ("*.figma.com", "https://figma.com/", true),
            ("figma.com", "https://www.figma.com/file/1", true),
            ("figma.com", "https://notfigma.com/", false),
            ("github.com/org/*", "https://github.com/Org/repo", true),
            ("github.com/org", "https://github.com/organic", false),
            ("https://git*.com", "https://gitlab.com/x", true),
            ("github.com/org", "https://github.com/%6Frg/repo?q=/", true),
            ("github.com/a+b", "https://github.com/a+b", true),
        ] {
            assert_eq!(matches(pattern, &website(url).unwrap()), expected, "{url}");
        }
    }

    #[test]
    fn first_enabled_rule_wins_after_edit_and_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let call = |m: &str, p: Value| service(dir.path(), m, &p).unwrap();
        let a = "0B0E1C1E-5B0A-4B8F-9D52-6A3E4B7E2F10";
        let b = "1B0E1C1E-5B0A-4B8F-9D52-6A3E4B7E2F10";
        call("links.save", json!({"sourceApp":" slack ","spaceID":a}));
        let rules = call(
            "links.save",
            json!({"hostPattern":"example.org","spaceID":b}),
        );
        assert_eq!(call("links.match", json!({"url":"example.org/path"})), b);
        assert_eq!(call("links.match", json!({"sender":"Slack"})), a);
        let link = json!({"sender":"Slack.exe","url":"https://example.org/"});
        assert_eq!(call("links.match", link.clone()), a);
        call("links.move", json!({"id":rules[1]["id"],"by":-1}));
        assert_eq!(call("links.match", link.clone()), b);
        let mut modified = rules[1].clone();
        modified["enabled"] = json!(false);
        call("links.save", modified);
        assert_eq!(call("links.match", link), a);
        call("links.remove", rules[0].clone());
        assert!(destination(dir.path(), "https://example.org/", None).is_none());
    }
}
