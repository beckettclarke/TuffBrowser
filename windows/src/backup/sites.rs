//! Windows stores one map keyed by origin. A Mac stores permissions by
//! origin, site settings and zoom by host, and external app links separately.
use super::*;

const KINDS: &[(&str, &str)] = &[
    ("camera", "camera"),
    ("microphone", "microphone"),
    ("geolocation", "location"),
    ("notifications", "notifications"),
];
const SWITCHES: &[(&str, &str)] = &[
    ("javascript", "javaScript"),
    ("popups", "popups"),
    ("sound", "sound"),
    ("images", "images"),
];
const WORDS: &[(&str, &str)] = &[
    ("autoplay", "autoplay"),
    ("cookies", "cookies"),
    ("downloads", "automaticDownloads"),
    ("clipboard", "clipboard"),
    ("userAgent", "userAgent"),
    ("customUserAgent", "customUserAgent"),
];

pub(super) fn write(pack: &mut archive::Pack, sites: &Value) -> Result<()> {
    let mut permissions = Vec::new();
    let mut apps = Vec::new();
    let mut settings = json!({});
    let mut zoom = json!({});
    for (origin, site) in sites.as_object().into_iter().flatten() {
        let url = url::Url::parse(origin).ok();
        let host = url.as_ref().and_then(|u| u.host_str()).unwrap_or(origin);
        let host = host.strip_prefix("www.").unwrap_or(host);
        let p = &site["permissions"];
        for &(win, mac) in KINDS {
            if let Some(answer) = p[win].as_str() {
                permissions.push(json!({"host":origin,"kind":mac,"granted":answer=="allow"}));
            }
        }
        for (key, value) in p.as_object().into_iter().flatten() {
            if let Some(scheme) = key.strip_prefix("app:")
                && value == "allow"
            {
                apps.push(format!("{origin}|{scheme}"));
            }
        }
        if site["zoom"].is_number() {
            zoom[host] = site["zoom"].clone();
        }
        for &(win, mac) in SWITCHES {
            if let Some(answer) = p[win].as_str() {
                settings[host][mac] = json!(answer == "allow");
            }
        }
        for &(win, mac) in WORDS {
            if p[win].is_string() {
                settings[host][mac] = p[win].clone();
            }
        }
        if p["neverSleep"] == "allow" {
            settings[host]["neverSleep"] = json!(true);
        }
    }
    pack.json("files/site-permissions.json", &permissions)?;
    pack.json("files/site-settings.json", &json!({"sites":settings}))?;
    pack.json("files/site-zoom.json", &zoom)?;
    pack.json("external-app-links.json", &apps)
}

fn site<'a>(sites: &'a mut Value, host: &str) -> &'a mut Value {
    let origin = if host.contains("://") {
        host.to_owned()
    } else {
        format!("https://{host}")
    };
    let entry = &mut sites[origin];
    if entry.is_null() {
        *entry = json!({"permissions":{}});
    }
    entry
}

fn answer(yes: bool) -> Value {
    json!(if yes { "allow" } else { "block" })
}

pub(super) fn read_mac(root: &Path) -> Result<Value> {
    let mut sites = json!({});
    let permissions = optional(&root.join("files/site-permissions.json"))?;
    for item in array(&permissions) {
        if let Some(host) = item["host"].as_str().filter(|h| !h.contains('*'))
            && let Some(&(win, _)) = KINDS.iter().find(|(_, mac)| item["kind"] == *mac)
        {
            site(&mut sites, host)["permissions"][win] = answer(item["granted"] == true);
        }
    }
    let settings = optional(&root.join("files/site-settings.json"))?;
    for (host, entry) in settings["sites"].as_object().into_iter().flatten() {
        if host.contains('*') {
            continue;
        }
        for &(win, mac) in SWITCHES {
            if let Some(on) = entry[mac].as_bool() {
                site(&mut sites, host)["permissions"][win] = answer(on);
            }
        }
        for &(win, mac) in WORDS {
            if entry[mac].is_string() {
                site(&mut sites, host)["permissions"][win] = entry[mac].clone();
            }
        }
        if entry["neverSleep"] == true {
            site(&mut sites, host)["permissions"]["neverSleep"] = json!("allow");
        }
    }
    let zoom = optional(&root.join("files/site-zoom.json"))?;
    for (host, level) in zoom.as_object().into_iter().flatten() {
        if !host.ends_with(':') && level.is_number() {
            site(&mut sites, host)["zoom"] = level.clone();
        }
    }
    for app in array(&optional(&root.join("external-app-links.json"))?) {
        if let Some((origin, scheme)) = app.as_str().and_then(|s| s.split_once('|')) {
            site(&mut sites, origin)["permissions"][format!("app:{scheme}")] = json!("allow");
        }
    }
    Ok(sites)
}
