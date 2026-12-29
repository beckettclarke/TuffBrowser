use super::*;
use uuid::Uuid;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(super) struct SiteMod {
    id: Uuid,
    host: String,
    css: String,
    js: String,
    zapped_selectors: Vec<String>,
    enabled: bool,
}

impl Default for SiteMod {
    fn default() -> Self {
        Self {
            id: Uuid::new_v4(),
            host: String::new(),
            css: String::new(),
            js: String::new(),
            zapped_selectors: Vec::new(),
            enabled: true,
        }
    }
}

fn normalize(input: &str) -> Option<String> {
    let input = input.trim().trim_start_matches("*.");
    let url = if input.contains("://") {
        Url::parse(input)
    } else {
        Url::parse(&format!("https://{input}"))
    }
    .ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let host = url.host_str()?.trim_matches('.');
    let host = host.strip_prefix("www.").unwrap_or(host);
    (!host.is_empty() && !host.contains('*')).then(|| host.to_owned())
}

impl Sites {
    pub(super) fn mods_service(&self, method: &str, params: &Value) -> Result<Value, String> {
        let store = &self.0.mods;
        store.check()?;
        if method == "sites.mods.list" {
            return serde_json::to_value(&*store.data.borrow()).map_err(|e| e.to_string());
        }
        let mut all = store.data.borrow().clone();
        let id = params["id"]
            .as_str()
            .map(Uuid::parse_str)
            .transpose()
            .map_err(|_| "Invalid mod ID.")?;
        let index = all.iter().position(|m| Some(m.id) == id);
        match method {
            "sites.mods.set" => {
                let host = params["host"]
                    .as_str()
                    .or_else(|| index.map(|i| all[i].host.as_str()))
                    .and_then(normalize)
                    .ok_or("Enter a site name.")?;
                let old = all
                    .iter()
                    .find(|m| m.host == host)
                    .or_else(|| index.map(|i| &all[i]));
                let mut item = old.cloned().unwrap_or_default();
                item.host = host;
                if let Some(css) = params["css"].as_str() {
                    item.css = css.into();
                }
                if let Some(js) = params["js"].as_str() {
                    item.js = js.into();
                }
                if let Some(enabled) = params["enabled"].as_bool() {
                    item.enabled = enabled;
                }
                if let Some(selectors) = params.get("zappedSelectors") {
                    item.zapped_selectors = serde_json::from_value(selectors.clone())
                        .map_err(|_| "Invalid selectors.")?;
                }
                all.retain(|m| m.id != item.id && Some(m.id) != id);
                all.push(item);
                all.sort_by(|a, b| a.host.cmp(&b.host));
            }
            "sites.mods.remove" => {
                all.remove(index.ok_or("Mod not found.")?);
            }
            _ => return Err("Unknown site mod request.".into()),
        }
        store.save(all)?;
        #[cfg(windows)]
        self.each_page(|page| {
            let _ = page.apply(self, false, true);
        });
        Ok(Value::Bool(true))
    }

    // Only send content for this document. The origin check also covers a
    // navigation between the callback and script execution.
    #[cfg(any(windows, test))]
    pub(super) fn mod_script(&self, url: &str, ready: bool, clear: bool) -> Option<String> {
        let url = Url::parse(url).ok()?;
        if !matches!(url.scheme(), "http" | "https") {
            return None;
        }
        let host = url.host_str()?;
        let mut css = Vec::new();
        let mut js = String::new();
        for item in self.0.mods.data.borrow().iter() {
            if !item.enabled
                || item.host.is_empty()
                || !(host == item.host
                    || host
                        .strip_suffix(&item.host)
                        .is_some_and(|prefix| prefix.ends_with('.')))
            {
                continue;
            }
            for selector in &item.zapped_selectors {
                css.push(format!("{selector} {{ display: none !important; }}"));
            }
            if !item.css.trim().is_empty() {
                css.push(item.css.trim().into());
            }
            if ready && !item.js.trim().is_empty() {
                js.push_str(&format!("try {{ (() => {{\n{}\n}})(); }} catch (e) {{ console.error('Tuff site mod', e); }}\n", item.js));
            }
        }
        if css.is_empty() && js.is_empty() && !clear {
            return None;
        }
        Some(format!(
            r#"(() => {{
            if (location.origin !== {}) return;
            const sheet = globalThis.__tuffSheet ??= new CSSStyleSheet();
            sheet.replaceSync({});
            if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
            {js}
        }})()"#,
            json!(url.origin().ascii_serialization()),
            json!(css.join("\n"))
        ))
    }
}
