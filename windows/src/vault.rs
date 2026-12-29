//! Settings names a saved item by ID. Only the window's own prompt gets the
//! fields, and Settings gets a success flag or a public error.
use serde_json::{Value, json};
use url::Url;
use uuid::Uuid;

mod forms;
#[cfg(windows)]
mod native;
#[cfg(windows)]
pub(crate) use native::autofill;
#[cfg(windows)]
pub use native::service;
#[cfg(test)]
mod tests;

#[derive(Clone, Copy)]
enum Action {
    Password(Option<Uuid>),
    Copy(Uuid),
    Card { profile: Uuid, id: Option<Uuid> },
}

const MISSING: &str = "That saved item is no longer available.";
const INVALID: &str = "Couldn’t open this saved item.";

fn uuid(v: &Value) -> Result<Uuid, &'static str> {
    Uuid::parse_str(v.as_str().ok_or(INVALID)?).map_err(|_| INVALID)
}

fn origin(input: &str) -> Option<String> {
    let input = input.trim();
    let url = if input.contains("://") {
        Url::parse(input)
    } else {
        Url::parse(&format!("https://{input}"))
    }
    .ok()?;
    (matches!(url.scheme(), "http" | "https")
        && url.username().is_empty()
        && url.password().is_none())
    .then(|| url.origin().ascii_serialization())
}

impl Action {
    fn parse(method: &str, params: &Value) -> Result<Self, &'static str> {
        let id = params
            .as_object()
            .ok_or(INVALID)?
            .get("id")
            .map(uuid)
            .transpose()?;
        match method {
            "passwords.edit" => Ok(Self::Password(id)),
            "passwords.copy" => Ok(Self::Copy(id.ok_or(INVALID)?)),
            "cards.edit" => Ok(Self::Card {
                profile: uuid(&params["profile"])?,
                id,
            }),
            _ => Err(INVALID),
        }
    }

    fn id(self) -> Option<Uuid> {
        match self {
            Self::Copy(id) => Some(id),
            Self::Password(id) | Self::Card { id, .. } => id,
        }
    }

    // cards.reveal takes only an ID. Resolve that ID against the active
    // profile's masked list before asking for the number.
    fn item(self, list: &Value) -> Result<Value, &'static str> {
        let rows = match self {
            Self::Card { .. } => list,
            _ if list["unavailable"] == false => &list["logins"],
            _ => return Err("Your passwords couldn’t be opened."),
        };
        let rows = rows.as_array().ok_or(INVALID)?;
        let Some(id) = self.id() else {
            return Ok(Value::Null);
        };
        rows.iter()
            .find(|row| uuid(&row["id"]) == Ok(id))
            .cloned()
            .ok_or(MISSING)
    }

    fn reason(self, item: &Value) -> Result<String, &'static str> {
        Ok(match self {
            Self::Password(None) => "Save a password in Tuff".into(),
            Self::Card { id: None, .. } => "Save a card in Tuff".into(),
            Self::Password(_) => format!(
                "Edit the password for {}",
                item["host"].as_str().ok_or(INVALID)?
            ),
            Self::Copy(_) => format!(
                "Copy the password for {}",
                item["host"].as_str().ok_or(INVALID)?
            ),
            Self::Card { .. } => {
                format!("Edit {} in Tuff", item["label"].as_str().ok_or(INVALID)?)
            }
        })
    }

    fn form(self, item: &Value, secret: &Value) -> Result<Value, &'static str> {
        let editing = self.id().is_some();
        let initial = |v: &Value| {
            if editing {
                v.as_str().map(str::to_owned).ok_or(MISSING)
            } else {
                Ok(String::new())
            }
        };
        let field = |label: &str, value: String, secure: bool| json!({"label":label, "value":value, "secure":secure});
        let (title, fields) = match self {
            Self::Password(_) => {
                let mut fields = Vec::new();
                if !editing {
                    fields.push(field("Website", String::new(), false));
                }
                fields.push(field("Username", initial(&item["username"])?, false));
                fields.push(field("Password", initial(&secret["password"])?, true));
                let key = match secret.get("totp") {
                    None if editing => return Err(MISSING),
                    Some(Value::Null) if item["hasCode"] == true => return Err(MISSING),
                    Some(Value::Null) | None => String::new(),
                    Some(value) => initial(value)?,
                };
                fields.push(field("One-time code key (optional)", key, true));
                (
                    if editing {
                        item["host"].as_str().ok_or(INVALID)?
                    } else {
                        "Add password"
                    },
                    fields,
                )
            }
            Self::Card { .. } => (
                if editing {
                    item["label"].as_str().ok_or(INVALID)?
                } else {
                    "Add card"
                },
                vec![
                    field("Card number", initial(&secret["number"])?, true),
                    field("Expiry date (MM/YY)", initial(&item["expiry"])?, false),
                    field("Name on card", initial(&item["name"])?, false),
                    field("Nickname (optional)", initial(&item["nickname"])?, false),
                ],
            ),
            Self::Copy(_) => return Err(INVALID),
        };
        Ok(json!({"title":title, "message":"", "confirm":"Save", "fields":fields}))
    }

    fn save(self, values: &[String]) -> Result<(&'static str, Value), &'static str> {
        match self {
            Self::Card { profile, id } => {
                let [number, expiry, name, nickname] = values else {
                    return Err(INVALID);
                };
                Ok((
                    "cards.save",
                    json!({"profile":profile, "id":id, "number":number,
                    "expiry":expiry, "name":name, "nickname":nickname}),
                ))
            }
            Self::Password(id) => {
                let (method, mut data, fields) = match id {
                    Some(id) => ("passwords.update", json!({"id":id}), values),
                    None => {
                        let [site, fields @ ..] = values else {
                            return Err(INVALID);
                        };
                        let origin =
                            origin(site).ok_or("Enter a website address, like example.com.")?;
                        ("passwords.save", json!({"origin":origin}), fields)
                    }
                };
                let [username, password, key] = fields else {
                    return Err(INVALID);
                };
                if password.is_empty() {
                    return Err("A login needs a password.");
                }
                data["username"] = json!(username.trim());
                data["password"] = json!(password);
                // Swift preserves the old key on null. An empty string clears it.
                data["totp"] = json!(key.trim());
                Ok((method, data))
            }
            Self::Copy(_) => Err(INVALID),
        }
    }
}
