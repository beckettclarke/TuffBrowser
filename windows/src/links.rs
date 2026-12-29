//! Rules come from the shared Swift core. Work on raw query components so a
//! signed value, fragment or second copy of a parameter keeps its encoding.
use serde::Deserialize;
use std::collections::HashSet;
use url::Url;

#[derive(Default, Deserialize)]
pub struct Tracking {
    prefixes: Vec<String>,
    names: HashSet<String>,
    hosts: Vec<Host>,
}
#[derive(Deserialize)]
struct Host {
    host: String,
    names: HashSet<String>,
}

impl Tracking {
    pub fn clean(&self, input: &str) -> Option<String> {
        let url = Url::parse(input).ok()?;
        if !matches!(url.scheme(), "http" | "https") {
            return None;
        }
        let host = url.host_str()?;
        let (address, fragment) = input.split_at(input.find('#').unwrap_or(input.len()));
        let (base, query) = address.split_once('?')?;
        let mut kept = vec![];
        let mut changed = false;
        for part in query.split('&') {
            let name = url::form_urlencoded::parse(part.as_bytes())
                .next()
                .map(|(name, _)| name.to_ascii_lowercase())
                .unwrap_or_default();
            if self.names.contains(&name)
                || self.prefixes.iter().any(|prefix| name.starts_with(prefix))
                || self.hosts.iter().any(|h| {
                    host.strip_suffix(&h.host)
                        .is_some_and(|prefix| prefix.is_empty() || prefix.ends_with('.'))
                        && h.names.contains(&name)
                })
            {
                changed = true;
            } else {
                kept.push(part);
            }
        }
        changed.then(|| {
            if kept.is_empty() {
                format!("{base}{fragment}")
            } else {
                format!("{base}?{}{fragment}", kept.join("&"))
            }
        })
    }
}

/// Avoid local servers, intranet names and explicit non-standard ports.
pub fn upgrade(input: &str) -> Option<String> {
    let mut url = Url::parse(input).ok()?;
    if url.scheme() != "http" || url.port().is_some() {
        return None;
    }
    let host = url.domain()?.trim_matches('.');
    if !host.contains('.')
        || [
            ".localhost",
            ".local",
            ".internal",
            ".lan",
            ".home.arpa",
            ".test",
        ]
        .iter()
        .any(|suffix| host.ends_with(suffix))
    {
        return None;
    }
    url.set_scheme("https").ok()?;
    Some(url.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserve_query_and_match_host_boundaries() {
        let tracker: Tracking = serde_json::from_str(r#"{"prefixes":["utm_"],"names":["gclid"],"hosts":[{"host":"example.org","names":["si"]}]}"#).unwrap();
        assert_eq!(
            tracker
                .clean("https://a.example.org/?a=%2f%20&si=x&UTM_a=1&%67clid=y&a=2#?si=z")
                .as_deref(),
            Some("https://a.example.org/?a=%2f%20&a=2#?si=z")
        );
        assert!(tracker.clean("https://otherexample.org/?si=x").is_none());
        assert_eq!(
            tracker
                .clean("https://example.org/?si=x#section")
                .as_deref(),
            Some("https://example.org/#section")
        );
    }
    #[test]
    fn upgrade_public_hosts_only() {
        assert_eq!(
            upgrade("http://example.org:80/p?q=2#abc").as_deref(),
            Some("https://example.org/p?q=2#abc")
        );
        for url in [
            "http://localhost/",
            "http://127.0.0.1/",
            "http://[::1]/",
            "http://internal/",
            "http://server.lan/",
            "http://example.org:8080/",
            "https://example.org/",
        ] {
            assert_eq!(upgrade(url), None);
        }
    }
}
