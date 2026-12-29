//! Taskbar destinations use only validated IDs. A title or a URL is never a
//! command-line argument, and private history must never reach Explorer.
use super::*;

type Entry = (String, String);

#[derive(PartialEq, Default)]
struct List {
    spaces: Vec<Entry>,
    closed: Vec<Entry>,
}

fn short(title: &str) -> String {
    let title = title.replace(['\0', '\n', '\r'], " ");
    if title.chars().count() <= 64 {
        title
    } else {
        title.chars().take(63).chain(['…']).collect()
    }
}

fn entries(settings: &Value, session: &Value) -> List {
    let mut result = List::default();
    if session["private"] == true || session["isPrivate"] == true || session["incognito"] == true {
        return result;
    }
    let profiles = items(&session["profiles"]);
    let spaces = items(&session["spaces"]);
    if spaces.len() > 1 {
        for space in spaces {
            let Ok(id) = guid(&space["id"]) else { continue };
            let mut name = text(&space["name"]).unwrap_or("Space").to_string();
            if profiles.len() > 1
                && let Some(p) = profiles.iter().find(|p| p["id"] == space["profile"])
                && let Some(profile) = text(&p["name"])
            {
                name.push_str(" · ");
                name.push_str(profile);
            }
            result.spaces.push((short(&name), format!("--space {id}")));
        }
    }
    let privacy = &settings["privacy"];
    if privacy["saveHistory"] == true && privacy["clearHistoryOnQuit"] == false {
        result.closed = items(&session["closedTabs"])
            .iter()
            .rev()
            .filter_map(|tab| {
                let id = guid(&tab["id"]).ok()?;
                let url = text(&tab["url"])?;
                let parsed = website(url);
                let title = text(&tab["customTitle"])
                    .or_else(|| text(&tab["title"]))
                    .or_else(|| parsed.as_ref()?.host_str())
                    .unwrap_or("Closed Tab");
                Some((short(title), format!("--reopen {id}")))
            })
            .take(8)
            .collect();
    }
    result
}

#[cfg(windows)]
pub fn jump_list(settings: &Value, session: &Value) {
    use std::sync::Mutex;
    static SHOWN: Mutex<Option<List>> = Mutex::new(None);
    if cfg!(test) || (trial() && std::env::var("TUFF_JUMP_LIST").as_deref() != Ok("1")) {
        return;
    }
    let next = entries(settings, session);
    let Ok(mut shown) = SHOWN.lock() else { return };
    if shown.as_ref() == Some(&next) {
        return;
    }
    if let Ok(program) = std::env::current_exe()
        && publish(&program, &next).is_ok()
    {
        *shown = Some(next);
    }
}

#[cfg(windows)]
fn publish(program: &Path, list: &List) -> windows::core::Result<()> {
    use windows::{
        Win32::{
            System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance},
            UI::Shell::{
                Common::{IObjectArray, IObjectCollection},
                DestinationList, EnumerableObjectCollection, ICustomDestinationList, IShellLinkW,
            },
        },
        core::{Interface, Result, w},
    };
    let _com = native::apartment()?;
    let object_array = |entries: &[Entry]| -> Result<IObjectArray> {
        unsafe {
            let collection: IObjectCollection =
                CoCreateInstance(&EnumerableObjectCollection, None, CLSCTX_INPROC_SERVER)?;
            for (title, args) in entries {
                let link = native::link(program, args, None, None, Some(title))?;
                collection.AddObject(&link)?;
            }
            collection.cast()
        }
    };
    unsafe {
        let target: ICustomDestinationList =
            CoCreateInstance(&DestinationList, None, CLSCTX_INPROC_SERVER)?;
        let mut slots = 0;
        let removed: IObjectArray = target.BeginList(&mut slots)?;
        let write = || -> Result<()> {
            let mut hidden = Vec::new();
            for index in 0..removed.GetCount()? {
                let mut buf = [0u16; 256];
                if let Ok(link) = removed.GetAt::<IShellLinkW>(index)
                    && link.GetArguments(&mut buf).is_ok()
                {
                    let end = buf.iter().position(|&n| n == 0).unwrap_or(buf.len());
                    hidden.push(String::from_utf16_lossy(&buf[..end]));
                }
            }
            let visible = |items: &[Entry]| {
                items
                    .iter()
                    .filter(|(_, args)| !hidden.contains(args))
                    .cloned()
                    .collect::<Vec<_>>()
            };
            let spaces = visible(&list.spaces);
            let closed = visible(&list.closed);
            let mut tasks = vec![
                ("New Tab".into(), "--new-tab".into()),
                ("New Window".into(), "--new-window".into()),
                ("New Incognito Window".into(), "--incognito".into()),
            ];
            // Recent items may be disabled in Windows. Spaces are still useful
            // as tasks, but recently closed pages must stay out of the list.
            if !spaces.is_empty()
                && target
                    .AppendCategory(w!("Spaces"), &object_array(&spaces)?)
                    .is_err()
            {
                tasks.extend(spaces);
            }
            if !closed.is_empty() {
                let _ = target.AppendCategory(w!("Recently Closed"), &object_array(&closed)?);
            }
            target.AddUserTasks(&object_array(&tasks)?)?;
            target.CommitList()
        };
        let result = write();
        if result.is_err() {
            let _ = target.AbortList();
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn history_never_leaks_from_private_or_clear_on_quit_sessions() {
        let mut session = json!({"closedTabs":[
            {"id":"095ddabc-7d7f-412a-b048-e7b251e1952f","url":"https://example.org/private","title":"Important"},
            {"id":"--new-window","url":"https://bad.org"}
        ]});
        let mut prefs = json!({"privacy":{"saveHistory":true,"clearHistoryOnQuit":false}});
        let list = entries(&prefs, &session);
        assert_eq!(
            list.closed,
            vec![(
                "Important".into(),
                "--reopen 095DDABC-7D7F-412A-B048-E7B251E1952F".into()
            )]
        );
        assert!(entries(&Value::Null, &session).closed.is_empty());
        prefs["privacy"]["clearHistoryOnQuit"] = json!(true);
        assert!(entries(&prefs, &session).closed.is_empty());
        prefs["privacy"]["clearHistoryOnQuit"] = json!(false);
        session["private"] = json!(true);
        assert!(entries(&prefs, &session).closed.is_empty());
    }
}
