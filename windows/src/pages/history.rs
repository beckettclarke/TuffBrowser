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

impl Profile<'_> {
    pub(super) fn history_command(
        &self,
        settings: &Value,
        archived: &[Value],
        cmd: &str,
        body: &Value,
    ) -> Reply {
        let saving = settings["privacy"]["saveHistory"].as_bool().unwrap_or(true);
        let query = text(&body["query"]);
        let host = text(&body["host"]).trim().to_lowercase();
        let archive = archived.iter().rev().filter(|entry| {
            !self.id.is_empty()
                && text(&entry["profileID"]).eq_ignore_ascii_case(self.id)
                && !text(&entry["url"]).is_empty()
        });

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
                page["saving"] = json!(saving);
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
                overview["archived"] = json!(archive.count());
                overview["saving"] = json!(saving);
                Ok(overview)
            }
            "history.archived" => {
                let query = query.to_lowercase();
                let items: Vec<_> = archive
                    .filter(|entry| {
                        query.is_empty()
                            || text(&entry["title"]).to_lowercase().contains(&query)
                            || text(&entry["url"]).to_lowercase().contains(&query)
                    })
                    .map(|entry| {
                        let url = text(&entry["url"]);
                        json!({
                            "id": entry["id"], "url": url, "title": text(&entry["title"]),
                            "time": archived_time(entry), "host": display_host(url), "iconHost": icon_host(url),
                        })
                    })
                    .collect();
                Ok(json!({"total":items.len(), "items":items, "saving":true}))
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
