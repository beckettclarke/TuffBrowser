use super::{Profile, Reply, array, display_host, icon_host, text};
use serde_json::{Value, json};
use uuid::Uuid;

fn seconds(ms: &Value) -> Option<f64> {
    ms.as_f64().map(|n| n / 1000.0)
}

fn archived_time(tab: &Value) -> Value {
    // Session files use Swift Codable's 2001 epoch. Pages use Unix milliseconds.
    let date = tab.get("archivedAt").unwrap_or(&tab["closedAt"]);
    if let Some(at) = date.as_f64() {
        json!(((at + 978_307_200.0) * 1000.0).round() as i64)
    } else {
        tab["time"].clone()
    }
}

struct ArchivedTab {
    id: Value,
    url: String,
    title: String,
    time: Value,
}

#[derive(Default)]
pub(super) struct Snapshot {
    saving: bool,
    count: usize,
    tabs: Vec<ArchivedTab>,
}

impl Snapshot {
    pub(super) fn new(cmd: &str, profile: &str, settings: &Value, archived: &[Value]) -> Self {
        // Keep navigation stacks on the UI thread. Search and URL parsing stay on the worker.
        let archive = archived.iter().rev().filter(|entry| {
            !profile.is_empty()
                && text(&entry["profileID"]).eq_ignore_ascii_case(profile)
                && !text(&entry["url"]).is_empty()
        });
        let mut snapshot = Self::default();
        if matches!(cmd, "history.list" | "history.overview") {
            snapshot.saving = settings["privacy"]["saveHistory"].as_bool().unwrap_or(true);
        }
        match cmd {
            "history.overview" => snapshot.count = archive.count(),
            "history.archived" => {
                snapshot.tabs = archive
                    .map(|entry| ArchivedTab {
                        id: entry["id"].clone(),
                        url: text(&entry["url"]).to_owned(),
                        title: text(&entry["title"]).to_owned(),
                        time: archived_time(entry),
                    })
                    .collect();
            }
            _ => {}
        }
        snapshot
    }
}

impl Profile<'_> {
    pub(super) fn history_command(&self, snapshot: Snapshot, cmd: &str, body: &Value) -> Reply {
        let query = text(&body["query"]);
        let host = text(&body["host"]).trim().to_lowercase();

        // Swift takes an absent/invalid UUID to mean every profile for these two calls.
        if matches!(cmd, "history.clear" | "history.deleteRange")
            && (self.id.len() != 36 || Uuid::parse_str(self.id).is_err())
        {
            return Err("Missing history profile".into());
        }
        match cmd {
            "history.list" => {
                let offset = body["offset"].as_u64().unwrap_or(0).min(i32::MAX as u64);
                let limit = body["limit"].as_u64().unwrap_or(200).min(500);
                let mut params = json!({"query":query, "offset":offset, "limit":limit});
                if !host.is_empty() {
                    params["host"] = json!(host);
                }
                for key in ["start", "end"] {
                    if let Some(time) = seconds(&body[key]) {
                        params[key] = json!(time);
                    }
                }
                let mut page = self.call("history.browse", params)?;
                let items = page
                    .get_mut("items")
                    .and_then(Value::as_array_mut)
                    .ok_or("Missing history results")?;
                for item in items.iter_mut().filter(|item| item.is_object()) {
                    item["time"] = json!(item["time"].as_f64().map(|t| t * 1000.0));
                    item["iconHost"] = json!(icon_host(text(&item["url"])));
                }
                page["saving"] = json!(snapshot.saving);
                Ok(page)
            }
            "history.overview" => {
                let mut ranges = vec![];
                if let Some(entries) = body["ranges"].as_object() {
                    for (name, range) in entries {
                        if let [a, b] = array(range)
                            && let (Some(start), Some(end)) = (seconds(a), seconds(b))
                        {
                            ranges.push(json!({"name": name, "start": start, "end": end}));
                        }
                    }
                }
                let sites = body["sites"].as_u64().unwrap_or(12).min(200);
                let mut overview =
                    self.call("history.overview", json!({"ranges":ranges, "sites":sites}))?;
                if !overview.is_object() {
                    return Err("Missing history overview".into());
                }
                overview["archived"] = json!(snapshot.count);
                overview["saving"] = json!(snapshot.saving);
                Ok(overview)
            }
            "history.archived" => {
                let query = query.to_lowercase();
                let items: Vec<_> = snapshot
                    .tabs
                    .into_iter()
                    .filter(|entry| {
                        query.is_empty()
                            || entry.title.to_lowercase().contains(&query)
                            || entry.url.to_lowercase().contains(&query)
                    })
                    .map(|entry| {
                        let mut item = json!({
                            "host": display_host(&entry.url), "iconHost": icon_host(&entry.url)
                        });
                        item["id"] = entry.id;
                        item["url"] = Value::String(entry.url);
                        item["title"] = Value::String(entry.title);
                        item["time"] = entry.time;
                        item
                    })
                    .collect();
                let mut result = json!({"total":items.len(), "saving":true});
                result["items"] = Value::Array(items);
                Ok(result)
            }
            "history.delete" => {
                let urls = array(&body["urls"]);
                if urls.is_empty() || !urls.iter().all(Value::is_string) {
                    return Ok(json!(false));
                }
                if !body["times"].is_null() {
                    // Unlike range queries, HistoryStore.deleteVisit takes milliseconds.
                    // Never broaden a malformed visit deletion to the URL's entire history.
                    let times = array(&body["times"]);
                    if times.len() != urls.len() || !times.iter().all(Value::is_number) {
                        return Ok(json!(false));
                    }
                    for (url, time) in urls.iter().zip(times) {
                        self.call("history.deleteVisit", json!({"url":url,"time":time}))?;
                    }
                } else {
                    self.call("history.delete", json!({"urls":urls}))?;
                }
                Ok(json!(true))
            }
            "history.deleteRange" => {
                let (Some(start), Some(end)) = (seconds(&body["start"]), seconds(&body["end"]))
                else {
                    return Ok(json!(false));
                };
                if end < start {
                    return Ok(json!(false));
                }
                self.call("history.deleteRange", json!({"start":start, "end":end}))?;
                Ok(json!(true))
            }
            "history.deleteHost" => {
                if host.is_empty() {
                    return Ok(json!(false));
                }
                self.call("history.deleteHost", json!({"host":host}))?;
                Ok(json!(true))
            }
            "history.clear" => {
                self.call("history.clear", json!({}))?;
                Ok(json!(true))
            }
            _ => Err("Unknown history command".into()),
        }
    }
}

#[test]
fn only_archive_requests_capture_tab_details() {
    let archived = [
        json!({"profileID":"work","url":"https://example.org","closedAt":1.5,
            "backForward":{"index":1,"pages":[{"url":"https://previous.org"},{"url":""}]}}),
        json!({"profileID":"work","url":"https://recent.org","time":123}),
        json!({"profileID":"work","url":""}),
        json!({"profileID":"other","url":"https://other.org"}),
    ];
    let snapshot = |cmd| Snapshot::new(cmd, "WORK", &Value::Null, &archived);
    for cmd in ["bm.tree", "history.list", "history.delete"] {
        let data = snapshot(cmd);
        assert!(data.tabs.is_empty());
        assert_eq!(data.count, 0);
    }
    let overview = snapshot("history.overview");
    assert_eq!(overview.count, 2);
    assert!(overview.tabs.is_empty());

    let tabs = snapshot("history.archived").tabs;
    assert_eq!(tabs.len(), 2);
    assert_eq!(tabs[0].time, 123);
    assert_eq!(tabs[1].time, 978307201500_i64);
}
