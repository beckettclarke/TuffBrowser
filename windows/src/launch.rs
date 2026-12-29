//! Protocol activations are data. Only an explicit command line may issue commands.
use serde_json::{Value, json};
use url::Url;

pub fn starts_private(words: &[String]) -> bool {
    matches!(words, [first, ..] if first == "--incognito")
        || matches!(words, [first, second, ..] if first == "--command" && second == "newIncognito")
}

pub fn actions(words: &[String]) -> Vec<Value> {
    let mut actions = vec![];
    let external = words.first().is_some_and(|s| s == "--open");
    let mut iter = words.iter().skip(usize::from(external)).peekable();
    while let Some(word) = iter.next() {
        let mut next = || iter.next_if(|w| !w.starts_with('-')).cloned();
        let cmd = word.strip_prefix("--").filter(|_| !external);
        match cmd {
            Some("new-window" | "incognito" | "new-tab" | "go") => {
                let name = match word.as_str() {
                    "--new-window" => "newWindow",
                    "--incognito" => "newIncognito",
                    "--go" => "go",
                    _ => "newTab",
                };
                actions.push(json!({"cmd":name,"url":next()}));
            }
            Some("select" | "close" | "back" | "forward" | "reload" | "space" | "reopen") => {
                actions.push(json!({"cmd":cmd,"id":next()}));
            }
            Some("tabs") => {
                if let Some(path) = next() {
                    actions.push(json!({"cmd":"writeTabs","path":path}));
                }
            }
            Some("command") => {
                if let Some(name) = next() {
                    actions.push(json!({"cmd":"command","name":name}));
                }
            }
            Some("app") => {
                if let Some(id) = next() {
                    actions.push(json!({"cmd":"app","id":id,"url":next()}));
                }
            }
            Some(_) => {}
            None if word.starts_with('-') => {}
            None => {
                let path = std::path::Path::new(word);
                let url = if path.is_file() {
                    std::path::absolute(path)
                        .ok()
                        .and_then(|p| Url::from_file_path(p).ok())
                } else {
                    Url::parse(word)
                        .ok()
                        .filter(|url| matches!(url.scheme(), "http" | "https" | "magnet"))
                };
                if let Some(url) = url {
                    actions.push(json!({"cmd":"link","url":url.as_str()}))
                }
            }
        }
    }
    actions
}

pub fn internal(address: &str) -> Option<&'static str> {
    let url = Url::parse(address).ok()?;
    if url.scheme() != "tuff"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some()
    {
        return None;
    }
    ["history", "bookmarks", "downloads", "settings"]
        .into_iter()
        .find(|&s| Some(s) == url.host_str())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn shell_open_cannot_run_commands() {
        let words = [
            "--open",
            "--command",
            "quit",
            "tuff://settings",
            "javascript:alert(1)",
            "https://example.org/",
        ];
        assert_eq!(
            actions(&words.map(String::from)),
            [json!({"cmd":"link","url":"https://example.org/"})]
        );
    }
    #[test]
    fn incognito_shortcuts_leave_the_regular_session_parked() {
        assert!(starts_private(
            &["--incognito", "https://example.org"].map(String::from)
        ));
        assert!(starts_private(
            &["--command", "newIncognito"].map(String::from)
        ));
        assert!(!starts_private(
            &["--open", "--incognito"].map(String::from)
        ));
        assert!(!starts_private(&[]));
    }

    #[test]
    fn optional_arguments_stop_at_next_command() {
        let result = actions(&["--new-tab", "--select", "id", "--reload"].map(String::from));
        assert_eq!(result[1], json!({"cmd":"select","id":"id"}));
        assert_eq!(result[2]["cmd"], "reload");
    }
    #[test]
    fn only_internal_origins_are_privileged() {
        assert_eq!(internal("tuff://history#foo"), Some("history"));
        for url in [
            "https://history",
            "tuff://history.bad",
            "tuff://foo@settings",
            "tuff://other",
            "tuff://settings:42",
        ] {
            assert_eq!(internal(url), None);
        }
    }
}
