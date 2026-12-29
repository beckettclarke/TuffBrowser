//! Counts for installed copies only. The report is built from a fixed list of
//! choices, without free text, profile data, browsing activity or hardware IDs.
use super::*;
use chrono::{NaiveDate, Utc};
use serde::{Deserialize, Serialize};

#[derive(Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
struct Counts {
    id: Option<Uuid>,
    last_day: Option<String>,
    last_version: Option<String>,
}

fn choices(settings: &Value) -> Value {
    // normalize constrains the text below to the built-in choices. It also
    // replaces malformed values in imported settings with their defaults.
    let s = crate::settings::normalize(settings.clone());
    let mut report = json!({});
    for (name, group, field) in [
        ("tab_layout", "tabs", "layout"),
        ("incognito_tab_layout", "tabs", "incognitoLayout"),
        ("background_style", "theme", "style"),
        ("appearance", "theme", "appearance"),
        ("space_colors", "theme", "useSpaceColors"),
        ("search_engine", "general", "searchEngine"),
        ("search_suggestions", "general", "searchSuggestions"),
        ("restore_session", "general", "restoreSession"),
        ("tab_sleep_minutes", "general", "sleepAfterMinutes"),
        ("reduce_motion", "general", "reduceMotion"),
        ("new_tab_position", "tabs", "newTabPosition"),
        ("bookmarks_bar", "tabs", "showBookmarksBar"),
        ("horizontal_folders", "tabs", "horizontalFolderStyle"),
        ("unified_tab_area", "tabs", "unifiedTabArea"),
        ("compact_rows", "tabs", "compactRows"),
        ("close_idle_tabs_hours", "tabs", "closeIdleAfterHours"),
        ("block_ads", "privacy", "blockAds"),
        ("save_history", "privacy", "saveHistory"),
        ("https_only", "privacy", "httpsOnly"),
        ("passwords", "privacy", "passwords"),
        ("translation_fallback", "privacy", "translationFallback"),
        ("user_agent", "advanced", "userAgent"),
        ("bangs", "mods", "bangs"),
    ] {
        report[name] = s[group][field].clone();
    }
    let page = if s["tabs"]["layout"] == "horizontal" {
        "newTabPageHorizontal"
    } else {
        "newTabPageVertical"
    };
    report["new_tab_page"] = s["tabs"][page].clone();
    report
}

impl Counts {
    fn record(
        &mut self,
        settings: &Value,
        status: &Value,
        today: NaiveDate,
        launch: bool,
    ) -> Vec<Value> {
        if settings["privacy"]["shareUsageStats"] != true {
            *self = Self::default();
            return vec![];
        }
        let Some(version) = status["version"]
            .as_str()
            .filter(|_| status["installed"] == true)
        else {
            return vec![];
        };
        let mut events = Vec::new();
        let id = *self.id.get_or_insert_with(Uuid::new_v4);
        let valid_version = |s: &str| {
            s.len() <= 64
                && s.bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".-+".contains(&c))
        };
        let mut add = |event: &str, mut properties: Value| {
            properties["product"] = json!("tuff");
            properties["$app_version"] = json!(version);
            properties["$os"] = json!("Windows");
            properties["channel"] = json!(if version.contains("nightly") {
                "nightly"
            } else {
                "stable"
            });
            properties["update_channel"] = json!(if status["nightly"] == true {
                "nightly"
            } else {
                "stable"
            });
            properties["auto_update"] = json!(status["automatic"] == true);
            properties["$process_person_profile"] = json!(false);
            properties["$geoip_disable"] = json!(true);
            events.push(
                json!({"event":event,"distinct_id":id.to_string().to_ascii_uppercase(),
                "properties":properties, "timestamp":Utc::now().to_rfc3339()}),
            );
        };
        if launch {
            if let Some(last) = self.last_version.replace(version.to_owned())
                && last != version
                && valid_version(&last)
            {
                add(
                    "app_updated",
                    json!({"from_version":last, "to_version":version}),
                );
            }
            add("app_launched", choices(settings));
        }
        let today = today.to_string();
        if self.last_day.as_ref() != Some(&today) {
            self.last_day = Some(today);
            add("daily_active", choices(settings));
        }
        events
    }
}

#[cfg(windows)]
#[derive(Default)]
pub struct Usage {
    last: Option<NaiveDate>,
}

#[cfg(windows)]
impl Usage {
    pub fn update(&mut self, data: &Path, settings: &Value) {
        if cfg!(debug_assertions) || trial() || std::env::var_os("TUFF_UPDATE_FEED").is_some() {
            return;
        }
        let today = Utc::now().date_naive();
        let path = data.join("usage.json");
        if settings["privacy"]["shareUsageStats"] != true {
            self.last = None;
            let _ = fs::remove_file(path);
            return;
        }
        if self.last == Some(today) {
            return;
        }
        let launch = self.last.replace(today).is_none();
        let Ok(status) = updates::service(data, "updates.status", &Value::Null) else {
            return;
        };
        if status["installed"] != true {
            return;
        }
        let mut counts: Counts = fs::read(&path)
            .ok()
            .and_then(|raw| serde_json::from_slice(&raw).ok())
            .unwrap_or_default();
        let events = counts.record(settings, &status, today, launch);
        if events.is_empty() || save(&path, &json!(counts)).is_err() {
            return;
        }
        std::thread::spawn(move || {
            use ureq::{
                Agent,
                tls::{RootCerts, TlsConfig, TlsProvider},
            };
            let http: Agent = Agent::config_builder()
                .tls_config(
                    TlsConfig::builder()
                        .provider(TlsProvider::NativeTls)
                        .root_certs(RootCerts::PlatformVerifier)
                        .build(),
                )
                .max_redirects(0)
                .timeout_global(Some(std::time::Duration::from_secs(15)))
                .build()
                .into();
            for mut event in events {
                // The same public ingestion key used by the Mac app.
                event["api_key"] = json!("phc_r0npcFJURhQDqmuHut0uUifgFbigkTfH3j2NM7bGhFT");
                let _ = http
                    .post("https://us.i.posthog.com/i/v0/e/")
                    .send_json(event);
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_only_known_choices_once_per_day_and_forgets_on_opt_out() {
        let mut saved = Counts::default();
        let mut s = crate::settings::defaults();
        let mut status = json!({"version":"1.2.3","installed":true});
        let date = NaiveDate::from_ymd_opt(2026, 12, 29).unwrap();
        assert!(saved.record(&s, &status, date, true).is_empty());
        s["privacy"]["shareUsageStats"] = json!(true);
        s["general"]["searchEngine"] = json!("https://private.test");
        s["advanced"]["userAgent"] = json!("custom");
        s["advanced"]["customUserAgent"] = json!("private agent");
        s["search"]["customTemplate"] = json!("https://private.test/?q=%s");
        s["tabs"]["showBookmarksBar"] = json!({"private":"title"});
        assert!(
            saved
                .record(&s, &json!({"installed":false}), date, true)
                .is_empty()
        );
        assert!(saved.id.is_none());
        let first = saved.record(&s, &status, date, true);
        assert_eq!(first.len(), 2);
        assert_eq!(first[0]["properties"]["user_agent"], "custom");
        assert!(!json!(first).to_string().contains("private"));
        assert!(saved.record(&s, &status, date, false).is_empty());
        let next = saved.record(&s, &status, date.succ_opt().unwrap(), false);
        assert_eq!(next[0]["event"], "daily_active");
        assert_eq!(first[0]["distinct_id"], next[0]["distinct_id"]);
        status["version"] = json!("1.3.0");
        let upgrade = saved.record(&s, &status, date.succ_opt().unwrap(), true);
        assert_eq!(upgrade[0]["event"], "app_updated");
        assert_eq!(upgrade[0]["properties"]["from_version"], "1.2.3");
        assert!(saved.record(&json!({}), &status, date, false).is_empty());
        assert!(saved.id.is_none() && saved.last_day.is_none());
    }
}
