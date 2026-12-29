use super::*;

// Both the old flat lists and the tree are serialized. Keep them in agreement,
// including a folder nested inside another folder in the unified tab area.
fn keep_pins(items: &mut Vec<Value>) -> Vec<Value> {
    let mut flat = Vec::new();
    items.retain_mut(|entry| {
        if let Some(tab) = entry.get("tab").filter(|t| t.is_object()) {
            if !tab["homeURL"].is_string() {
                return false;
            }
            flat.push(tab.clone());
        } else if let Some(folder) = entry.get_mut("folder").filter(|f| f.is_object()) {
            let tabs = if let Some(children) = folder["items"].as_array_mut() {
                keep_pins(children)
            } else {
                array(&folder["tabs"])
                    .iter()
                    .filter(|t| t["homeURL"].is_string())
                    .cloned()
                    .collect()
            };
            if tabs.is_empty() {
                return false;
            }
            flat.extend_from_slice(&tabs);
            folder["tabs"] = Value::Array(tabs);
        } else {
            return false;
        }
        true
    });
    flat
}

pub(super) fn filter(session: &mut Value, items: &[&str]) -> Result<()> {
    let spaces = array(&session["spaces"]);
    if spaces.is_empty() || !spaces.iter().all(Value::is_object) {
        return Err("The spaces in this backup can’t be read.".into());
    }
    if !(items.contains(&"tabs") && items.contains(&"history")) {
        scrub(session, items.contains(&"tabs"));
    }
    Ok(())
}

fn scrub(value: &mut Value, tabs: bool) {
    match value {
        Value::Array(list) => list.iter_mut().for_each(|v| scrub(v, tabs)),
        Value::Object(object) => {
            for name in [
                "closedWindows",
                "closedTabs",
                "archivedTabs",
                "history",
                "historyStored",
                "sessionState",
                "homeLanding",
                "backForward",
            ] {
                object.remove(name);
            }
            if !tabs {
                if let Some(spaces) = object.get_mut("spaces").and_then(Value::as_array_mut) {
                    for space in spaces.iter_mut().filter_map(Value::as_object_mut) {
                        let mut kept = match space.remove("tabItems") {
                            Some(Value::Array(items)) => items,
                            _ => Vec::new(),
                        };
                        let flat = keep_pins(&mut kept);
                        if !kept.is_empty() {
                            space.insert("tabItems".into(), Value::Array(kept));
                        }
                        space.insert("tabs".into(), Value::Array(flat));
                        space.remove("selected");
                        space.remove("split");
                    }
                }
                if let Some(home) = object.get("homeURL").filter(|v| v.is_string())
                    && object.get("url") != Some(home)
                {
                    object.insert("url".into(), home.clone());
                    object.insert("title".into(), json!(""));
                }
            }
            object.values_mut().for_each(|v| scrub(v, tabs));
        }
        _ => {}
    }
}

pub(super) fn settings(mut current: Value, incoming: Value) -> Result<Value> {
    if !incoming["theme"].is_object() {
        return Err("The settings in this backup can’t be read.".into());
    }
    let Value::Object(given) = incoming else {
        return Err(INVALID.into());
    };
    let merged = current.as_object_mut().ok_or(INVALID)?;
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
    Ok(current)
}
