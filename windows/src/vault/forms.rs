//! Reuse the field recognition and fill functions from TuffKit. A user
//! action runs this in the main document's isolated world. There is no page
//! message bridge, submission observer or automatic access to saved data.
use serde_json::{Value, json};

pub(super) fn script() -> Option<String> {
    let password = include_str!("../../Shield/passwords.js");
    let contact = include_str!("../../Shield/forms.js");
    fn part<'a>(src: &'a str, start: &str, end: &str) -> Option<&'a str> {
        src.get(src.find(start)?..)?.split_once(end).map(|p| p.0)
    }
    let password_rules = part(password, "var textTypes", "// The listeners")?;
    let visible = part(password, "function focusVisible", "var focused")?;
    let password_fill = part(password, "function setValue", "})();")?;
    let contact_rules = part(contact, "var textTypes", "var focused")?;
    let contact_fill = part(contact, "function setVal", "})();")?;
    Some(format!(
        r#"(() => {{
        if (!isSecureContext || origin !== location.origin || location.protocol !== 'https:') return null;
        const login = (()=>{{
            {password_rules}
            {visible}
            var focused = null, filling = false;
            {password_fill}
            return el => isInput(el) && focusVisible(el) && fieldKind(el);
        }})();
        const contact = (()=>{{
            {contact_rules}
            var focused = null;
            {contact_fill}
            return el => isField(el) && onScreen(el) && (offeredCardKind(el) || contactKind(el))?.kind;
        }})();
        const target = document.activeElement;
        const field = login(target) || contact(target);
        if (!field || target.disabled || target.readOnly || !target.isConnected) return null;
        const kind = ['username','password','one-time-code'].includes(field) ? 'passwords' :
            field.startsWith('cc-') ? 'cards' : 'contacts';
        if (field === 'new-password') return null;
        const token = crypto.randomUUID();
        const address = location.href;
        window.__tuffFill = (key,site,values) => {{
            if (token !== key || origin !== site || location.href !== address ||
                target !== document.activeElement || !target.isConnected || target.readOnly ||
                target.disabled || (login(target) || contact(target)) !== field) return false;
            delete window.__tuffFill;
            if (kind === 'cards') return !!window.__tuffContacts.fillCard(site,values,true);
            if (kind === 'contacts') return !!window.__tuffContacts.fill(site,values,true);
            if (field === 'one-time-code') return !!values.code && window.__tuffPasswords.fillCode(site,values.code);
            return window.__tuffPasswords.fill(site,values.username,values.password,false);
        }};
        return {{field, kind, token, site:origin}};
    }})()"#
    ))
}

pub(super) fn choices(kind: &str, field: &str, found: &Value) -> Vec<(String, String)> {
    let rows = match kind {
        "passwords" => &found["exact"],
        "contacts" => &found["addresses"],
        "cards" => &found["cards"],
        _ => return vec![],
    };
    rows.as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let id = super::uuid(&row["id"]).ok()?;
            let label = match kind {
                "passwords" if field == "one-time-code" && row["hasCode"] != true => return None,
                "passwords" => row["username"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .or(row["host"].as_str())?,
                "contacts" => row["title"].as_str()?,
                _ => row["label"].as_str()?,
            };
            Some((id.to_string(), label.to_owned()))
        })
        .collect()
}

pub(super) fn fill(
    kind: &str,
    field: &str,
    token: &str,
    origin: &str,
    answer: &Value,
) -> Option<String> {
    let values = match kind {
        "cards" => answer["whole"].as_object().map(|o| json!(o))?,
        "contacts" => answer.as_object().map(|o| json!(o))?,
        "passwords" if field == "one-time-code" => json!({"code":answer["code"].as_str()?}),
        "passwords" => {
            json!({"username":answer["username"].as_str()?,"password":answer["password"].as_str()?})
        }
        _ => return None,
    };
    Some(format!(
        "window.__tuffFill?.({},{},{values})",
        json!(token),
        json!(origin)
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fill_is_user_initiated_and_document_bound() {
        let script = script().unwrap();
        assert!(!script.contains("addEventListener"));
        assert!(!script.contains("postMessage"));
        assert!(script.contains("target !== document.activeElement"));
        assert!(script.contains("origin !== site"));
        assert!(script.contains("token !== key"));
    }
    #[test]
    fn only_offer_matching_items_and_fill_requested_fields() {
        let item = json!({"id":uuid::Uuid::new_v4(),"username":"Example","hasCode":false});
        let rows = json!({"exact":[item],"related":[item]});
        assert_eq!(choices("passwords", "username", &rows).len(), 1);
        assert!(choices("passwords", "one-time-code", &rows).is_empty());
        let reply = json!({"username":"sample","password":"unused","code":"123456"});
        let code = fill(
            "passwords",
            "one-time-code",
            "token",
            "https://example.org",
            &reply,
        )
        .unwrap();
        assert!(!code.contains("unused"));
        assert!(!code.contains("sample"));
        assert!(fill("cards", "cc-number", "token", "https://example.org", &reply).is_none());
    }
}
