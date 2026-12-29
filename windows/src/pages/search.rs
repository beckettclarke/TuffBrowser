use super::{INTERNAL, array, display_host, text};
use crate::core::Core;
use serde_json::{Value, json};
use std::{sync::LazyLock, time::Duration};
use ureq::{
    Agent,
    tls::{RootCerts, TlsConfig, TlsProvider},
};
use url::Url;

const LIMIT: usize = 8;

fn options(settings: &Value, query: &str) -> Value {
    json!({
        "text":query, "engine":settings["general"]["searchEngine"].as_str().unwrap_or("google"),
        "template":text(&settings["search"]["customTemplate"]),
        "bangs":settings["mods"]["bangs"].as_bool().unwrap_or(true),
    })
}

pub fn resolve(core: &Core, settings: &Value, input: &str) -> String {
    let input = input.trim();
    // Drive letters aren't URL schemes. The Swift resolver handles POSIX paths.
    #[cfg(windows)]
    if std::path::Path::new(input).is_absolute()
        && let Ok(file) = Url::from_file_path(input)
    {
        return file.into();
    }
    let found = core
        .ask("search.resolve", options(settings, input))
        .unwrap_or_default();
    found
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| fallback(settings, input))
}

// The core owns the full domain list and bang resolution. Keep plain addresses,
// local servers and the user's chosen search engine working if it is unavailable.
fn fallback(settings: &Value, input: &str) -> String {
    if let Ok(url) = Url::parse(input)
        && matches!(url.scheme(), "https" | "http" | "file" | "tuff")
    {
        return url.into();
    }
    let authority = input.split(['/', '?', '#']).next().unwrap_or_default();
    if !authority.is_empty()
        && !authority.contains(['@', '\\'])
        && !authority.chars().any(char::is_whitespace)
        && let Ok(mut url) = Url::parse(&format!("http://{input}"))
        && let Some(host) = url.host_str()
    {
        let suffix = host.rsplit('.').next().unwrap_or_default();
        let local = host == "localhost"
            || authority.parse::<std::net::Ipv4Addr>().is_ok()
            || host.starts_with('[')
            || authority.contains(':')
            || input.strip_prefix(authority) == Some("/") && !host.contains('.')
            || matches!(
                suffix,
                "local"
                    | "localhost"
                    | "test"
                    | "internal"
                    | "lan"
                    | "home"
                    | "intranet"
                    | "example"
            );
        if local {
            return url.into();
        }
        if host.contains('.') && suffix.len() >= 2 && !suffix.chars().all(|c| c.is_ascii_digit()) {
            let _ = url.set_scheme("https");
            return url.into();
        }
    }
    search_url(settings, input)
}

fn search_url(settings: &Value, query: &str) -> String {
    let encoded: String = url::form_urlencoded::byte_serialize(query.as_bytes()).collect();
    let query = encoded.replace('+', "%20");
    let template = text(&settings["search"]["customTemplate"]).trim();
    let prefix = match text(&settings["general"]["searchEngine"]) {
        "duckduckgo" => "https://duckduckgo.com/?q=",
        "bing" => "https://www.bing.com/search?q=",
        "brave" => "https://search.brave.com/search?q=",
        "ecosia" => "https://www.ecosia.org/search?q=",
        "kagi" => "https://kagi.com/search?q=",
        "startpage" => "https://www.startpage.com/do/search?q=",
        "perplexity" => "https://www.perplexity.ai/search?q=",
        "custom"
            if template.contains("%s")
                && let Ok(url) = Url::parse(&template.replace("%s", &query))
                && matches!(url.scheme(), "http" | "https") =>
        {
            return url.into();
        }
        _ => "https://www.google.com/search?q=",
    };
    format!("{prefix}{query}")
}

fn request(settings: &Value, profile: &str, query: &str) -> Value {
    let mut params = options(settings, query);
    params["profile"] = json!(profile);
    params["history"] =
        json!(settings["private"] != true && settings["search"]["historySuggestions"] != false);
    params["bookmarks"] = json!(settings["search"]["bookmarkSuggestions"] != false);
    // The host shows rows, without overwriting what was typed in the field.
    params["completes"] = json!(false);
    params
}

pub fn suggestions(
    core: &Core,
    settings: &Value,
    profile: &str,
    tabs: &[Value],
    query: &str,
) -> Vec<Value> {
    let found = core
        .ask("search.suggest", request(settings, profile, query))
        .unwrap_or_default();
    let mut rows = mix(settings, tabs, query.trim(), &found);
    if rows.len() < LIMIT
        && let Some(url) = remote_url(settings, &found)
        && let Some(remote) = remote(url)
    {
        add_remote(&mut rows, settings, query.trim(), &remote);
    }
    rows
}

fn add<'a>(rows: &'a mut Vec<Value>, title: &str, url: &str) -> Option<&'a mut Value> {
    if rows.len() >= LIMIT
        || url.is_empty()
        || url == "about:blank"
        || rows.iter().any(|row| row["url"] == url)
        || Url::parse(url).is_ok_and(|u| u.scheme() == "javascript")
    {
        return None;
    }
    let mut row = json!({"url":url, "title":title});
    if title.trim().is_empty() {
        row["title"] = json!(display_host(url));
    }
    rows.push(row);
    rows.last_mut()
}

fn add_core(rows: &mut Vec<Value>, item: &Value) {
    if let Some(row) = add(rows, text(&item["title"]), text(&item["url"])) {
        row["symbol"] = json!(match text(&item["kind"]) {
            "search" => "magnifyingglass",
            "go" => "arrow.up.right",
            "bookmark" => "star",
            _ => "clock",
        });
        row["subtitle"] = item["subtitle"].clone();
    }
}

fn mix(settings: &Value, tabs: &[Value], typed: &str, found: &Value) -> Vec<Value> {
    let query = found["query"].as_str().unwrap_or(typed);
    let items = array(&found["items"]);
    let first = if query.is_empty() && found["bang"].is_null() {
        0
    } else {
        found["first"].as_u64().unwrap_or(items.len() as u64) as usize
    };
    let (leading, rest) = items.split_at(first.min(items.len()));
    let mut rows = Vec::with_capacity(LIMIT);
    for item in leading {
        add_core(&mut rows, item);
    }
    if rows.is_empty() && !typed.is_empty() {
        add(&mut rows, typed, &fallback(settings, typed));
    }
    // The command bar can already be showing the default action for typed text.
    if let Some(row) = rows.first_mut() {
        row["primary"] = json!(true);
    }
    if !found["bang"].is_null() {
        return rows;
    }

    let lower = query.to_lowercase();
    if settings["search"]["openTabSuggestions"] != false {
        let mut matches: Vec<_> = tabs
            .iter()
            .filter(|tab| {
                !matches!(text(&tab["url"]), "" | "about:blank")
                    && tab["selected"] != true
                    && (lower.is_empty()
                        || ["title", "url", "customTitle"]
                            .iter()
                            .any(|key| text(&tab[*key]).to_lowercase().contains(&lower)))
            })
            .collect();
        if lower.is_empty() {
            let last = |tab: &Value| tab["lastActive"].as_f64().unwrap_or_default();
            matches.sort_by(|a, b| last(b).total_cmp(&last(a)));
        }
        for tab in matches
            .into_iter()
            .take(if lower.is_empty() { 4 } else { 2 })
        {
            let title = tab["customTitle"]
                .as_str()
                .filter(|s| !s.is_empty())
                .unwrap_or(text(&tab["title"]));
            // Only tabs have selectable IDs. Core row IDs are for deduplication.
            if let Some(row) = add(&mut rows, title, text(&tab["url"]))
                && let Some(id) = tab.get("id")
            {
                row["id"] = id.clone();
            }
        }
    }
    if lower.chars().count() >= 3 {
        for (name, title) in INTERNAL {
            if name.starts_with(&lower)
                && let Some(row) = add(&mut rows, title, &format!("tuff://{name}"))
            {
                row["subtitle"] = json!("Tuff");
                row["symbol"] = json!("arrow.up.right");
            }
        }
    }
    for item in rest {
        add_core(&mut rows, item);
    }
    rows
}

fn remote_url<'a>(settings: &Value, found: &'a Value) -> Option<&'a str> {
    // Only the core can decide whether typed text may leave this machine.
    if settings["private"] == true
        || settings["general"]["searchSuggestions"] != true
        || !found["bang"].is_null()
    {
        return None;
    }
    found["suggestURL"]
        .as_str()
        .filter(|s| s.starts_with("https://"))
}

fn remote(url: &str) -> Option<Value> {
    static CLIENT: LazyLock<Agent> = LazyLock::new(|| {
        Agent::config_builder()
            .tls_config(
                TlsConfig::builder()
                    .provider(TlsProvider::NativeTls)
                    .root_certs(RootCerts::PlatformVerifier)
                    .build(),
            )
            .max_redirects(0)
            .timeout_global(Some(Duration::from_millis(600)))
            .build()
            .into()
    });
    CLIENT
        .get(url)
        .call()
        .ok()?
        .body_mut()
        .with_config()
        .limit(64 * 1024)
        .read_json()
        .ok()
}

fn add_remote(rows: &mut Vec<Value>, settings: &Value, original: &str, response: &Value) {
    let lower = original.to_lowercase();
    for title in array(&response[1])
        .iter()
        .filter_map(Value::as_str)
        .filter(|s| !s.trim().is_empty() && s.to_lowercase() != lower)
        .take(5)
    {
        // OpenSearch offers words, never a destination selected by the response.
        if let Some(row) = add(rows, title, &search_url(settings, title)) {
            row["symbol"] = json!("magnifyingglass");
            row["subtitle"] = json!("Search the web");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fallback_separates_sites_local_servers_and_searches() {
        let settings = json!({"general":{"searchEngine":"duckduckgo"}});
        for (input, want) in [
            ("example.org/a b", "https://example.org/a%20b"),
            ("tuff://bookmarks", "tuff://bookmarks"),
            ("localhost:8080/path", "http://localhost:8080/path"),
            ("[::1]:9090/", "http://[::1]:9090/"),
            ("10.0.0.1", "http://10.0.0.1/"),
            ("3.14", "https://duckduckgo.com/?q=3.14"),
            ("127", "https://duckduckgo.com/?q=127"),
            (
                "birds & bees+",
                "https://duckduckgo.com/?q=birds%20%26%20bees%2B",
            ),
            (
                "javascript:alert(1)",
                "https://duckduckgo.com/?q=javascript%3Aalert%281%29",
            ),
        ] {
            assert_eq!(fallback(&settings, input), want, "{input}");
        }
        let custom = json!({"general":{"searchEngine":"custom"},"search":{"customTemplate":"https://example.com/?find=%s"}});
        assert_eq!(
            fallback(&custom, "c++"),
            "https://example.com/?find=c%2B%2B"
        );
    }

    #[test]
    fn recent_tabs_first_and_no_duplicates_or_blank_tabs() {
        let tabs = [
            json!({"id":"a","url":"https://one.org","lastActive":1}),
            json!({"id":"b","url":"https://two.org","lastActive":8}),
            json!({"id":"c","url":"about:blank","lastActive":10}),
        ];
        let found = json!({"query":"","items":[{"url":"https://one.org"},{"url":"https://three.org","id":"history:3"}]});
        let rows = mix(&Value::Null, &tabs, "", &found);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0]["id"], "b");
        assert_eq!(rows[1]["id"], "a");
        assert_eq!(rows[2]["title"], "three.org");
        assert!(rows[2].get("id").is_none());
    }

    #[test]
    fn suggestions_keep_core_order_around_tabs_and_internal_pages() {
        let tabs =
            [json!({"id":"abc","url":"https://news.example.org/","customTitle":"History news"})];
        let mut found = json!({"query":"hist","first":1,"items":[
            {"kind":"search","title":"hist","url":"https://example.org/search?q=hist","id":"search:hist"},
            {"kind":"bookmark","title":"Timeline","url":"https://timeline.org/"},
            {"kind":"bookmark","title":"Script","url":"javascript:alert(1)"},
            {"kind":"history","url":"https://news.example.org/"}
        ]});
        let rows = mix(&Value::Null, &tabs, "hist", &found);
        assert_eq!(rows.len(), 4);
        assert!(rows[0].get("id").is_none());
        assert_eq!(rows[1]["id"], "abc");
        assert_eq!(rows[2]["url"], "tuff://history");
        assert_eq!(rows[3]["title"], "Timeline");
        found["bang"] = json!({"trigger":"g"});
        assert_eq!(mix(&Value::Null, &tabs, "!g hist", &found), rows[..1]);
    }

    #[test]
    fn privacy_settings_gate_local_and_remote_queries() {
        let mut settings = json!({"private":true, "general":{"searchSuggestions":true},
            "mods":{"bangs":false},"search":{"bookmarkSuggestions":false,"openTabSuggestions":false}});
        let mut found = json!({"suggestURL":"https://search.example/suggest"});
        let params = request(&settings, "p", "birds");
        assert_eq!(params["history"], false);
        assert_eq!(params["bookmarks"], false);
        assert_eq!(params["bangs"], false);
        assert!(remote_url(&settings, &found).is_none());
        assert!(
            mix(
                &settings,
                &[json!({"id":"a","url":"https://example.org"})],
                "",
                &found
            )
            .is_empty()
        );
        settings["private"] = json!(false);
        assert!(remote_url(&settings, &found).is_some());
        settings["general"]["searchSuggestions"] = json!(false);
        assert!(remote_url(&settings, &found).is_none());
        settings["general"]["searchSuggestions"] = json!(true);
        found["bang"] = json!({"trigger":"w"});
        assert!(remote_url(&settings, &found).is_none());
    }

    #[test]
    fn opensearch_rows_are_unique_searches_not_navigations() {
        let mut rows = vec![];
        let response = json!(["tu", ["TU", "tuff", "tuff", 1, "https://example.com"], {}]);
        add_remote(&mut rows, &Value::Null, "tu", &response);
        assert_eq!(rows.len(), 2);
        assert_eq!(
            rows[1]["url"],
            "https://www.google.com/search?q=https%3A%2F%2Fexample.com"
        );
    }
}
