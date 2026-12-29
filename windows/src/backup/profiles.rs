use super::*;

#[derive(Serialize, Deserialize, PartialEq, Debug, Clone)]
pub(super) struct Profile {
    pub id: String,
    name: String,
}

fn id(raw: &str) -> Result<String> {
    Ok(Uuid::parse_str(raw)
        .map_err(|_| INVALID)?
        .to_string()
        .to_ascii_uppercase())
}

pub(super) fn list(v: &Value) -> Result<Vec<Profile>> {
    if v.is_null() {
        return Ok(vec![]);
    }
    let mut profiles: Vec<Profile> = serde_json::from_value(v.clone()).map_err(|_| INVALID)?;
    let mut ids = BTreeSet::new();
    for profile in &mut profiles {
        profile.id = id(&profile.id)?;
        if !ids.insert(profile.id.clone()) {
            return Err(INVALID.into());
        }
    }
    Ok(profiles)
}

// Without Spaces, imported data needs a destination here. With Spaces it is
// the local lists the user didn't select that may need a new home.
pub(super) fn mapping(
    backup: &[Profile],
    local: &[Profile],
    items: &[&str],
    choices: &Value,
) -> Option<Value> {
    let keeping = items.contains(&"spaces");
    let moving: Vec<_> = ["bookmarks", "history", "passwords", "cookies"]
        .into_iter()
        .filter(|key| {
            if keeping {
                *key != "cookies" && !items.contains(key)
            } else {
                items.contains(key)
            }
        })
        .collect();
    if moving.is_empty() {
        return None;
    }
    let (from, to) = if keeping {
        (local, backup)
    } else {
        (backup, local)
    };
    let sources: Vec<_> = from
        .iter()
        .filter(|p| !to.iter().any(|d| d.id == p.id))
        .collect();
    if sources.is_empty() {
        return None;
    }
    let mut map = BTreeMap::new();
    for source in &sources {
        let chosen = choices
            .get(&source.id)
            .or_else(|| choices.get(source.id.to_ascii_lowercase()))
            .and_then(Value::as_str)
            .and_then(|id| to.iter().find(|p| p.id.eq_ignore_ascii_case(id)));
        let same = |p: &Profile| p.name.to_lowercase() == source.name.to_lowercase();
        let suggested = || {
            let mut matches = to.iter().filter(|p| same(p));
            let one = matches.next()?;
            (matches.next().is_none() && sources.iter().filter(|p| same(p)).count() == 1)
                .then_some(one)
        };
        if let Some(dest) = chosen.or_else(suggested) {
            map.insert(source.id.clone(), dest.id.clone());
        }
    }
    Some(json!({"keepsLocal":keeping,"items":moving,"sources":sources,"destinations":to,"map":map}))
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Cookie {
    name: String,
    value: String,
    domain: String,
    path: String,
    expires: Option<f64>,
    secure: bool,
    http_only: bool,
    same_site: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct CookieSet {
    profile: String,
    #[serde(default)]
    shared: bool,
    cookies: Vec<Cookie>,
}

pub(super) fn cookies(value: Value, map: &Value, expected: Option<&[Profile]>) -> Result<Value> {
    let sets: Vec<CookieSet> =
        serde_json::from_value(value).map_err(|_| "The cookies in this backup can’t be read.")?;
    let mut merged = Vec::<CookieSet>::new();
    let mut seen = BTreeSet::new();
    for set in sets {
        let source = id(&set.profile)?;
        let profile = map[&source].as_str().unwrap_or(&source);
        let index = merged
            .iter()
            .position(|s| s.profile == profile)
            .unwrap_or_else(|| {
                merged.push(CookieSet {
                    profile: profile.to_owned(),
                    shared: false,
                    cookies: Vec::new(),
                });
                merged.len() - 1
            });
        merged[index].shared |= set.shared;
        // When two profiles become one the first copy of a cookie wins.
        for c in set.cookies {
            if seen.insert((index, c.name.clone(), c.domain.clone(), c.path.clone())) {
                merged[index].cookies.push(c);
            }
        }
    }
    if let Some(expected) = expected
        && (merged.len() != expected.len()
            || expected
                .iter()
                .any(|p| !merged.iter().any(|s| s.profile == p.id)))
    {
        return Err("The cookies of one of your profiles couldn’t be read.".into());
    }
    Ok(serde_json::to_value(merged)?)
}

#[cfg(windows)]
pub(super) mod web;
