//! Keep WebView2's command IDs and deferral alive while the browser draws
//! the menu. Dropping a menu without a selection cancels it.
use super::*;
use webview2_com::{ContextMenuRequestedEventHandler, take_pwstr};
use windows::{
    Win32::Foundation::POINT,
    core::{BOOL, PWSTR, Result},
};

pub(super) struct Menu {
    request: ICoreWebView2ContextMenuRequestedEventArgs,
    deferral: ICoreWebView2Deferral,
    commands: Vec<i32>,
}
impl Menu {
    pub fn select(self, command: Option<i32>) {
        if let Some(id) = command.filter(|id| self.commands.contains(id)) {
            unsafe {
                let _ = self.request.SetSelectedCommandId(id);
            }
        }
    }
}
impl Drop for Menu {
    fn drop(&mut self) {
        unsafe {
            let _ = self.deferral.Complete();
        }
    }
}

fn items(
    collection: &ICoreWebView2ContextMenuItemCollection,
    commands: &mut Vec<i32>,
    depth: u8,
) -> Result<Vec<Value>> {
    let mut count = 0;
    let mut items = vec![];
    unsafe {
        collection.Count(&mut count)?;
        for i in 0..count.min(256) {
            if commands.len() >= 512 {
                break;
            }
            let entry = collection.GetValueAtIndex(i)?;
            let mut kind = COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND::default();
            entry.Kind(&mut kind)?;
            if kind == COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_SEPARATOR {
                items.push(Value::Null);
                continue;
            }
            let (mut label, mut shortcut) = (PWSTR::null(), PWSTR::null());
            entry.Label(&mut label)?;
            let title = take_pwstr(label)
                .replace("&&", "\0")
                .replace('&', "")
                .replace('\0', "&");
            let _ = entry.ShortcutKeyDescription(&mut shortcut);
            let keys = if shortcut.is_null() {
                String::new()
            } else {
                take_pwstr(shortcut)
            };
            let (mut checked, mut enabled) = (BOOL::default(), BOOL::default());
            entry.IsEnabled(&mut enabled)?;
            let _ = entry.IsChecked(&mut checked);
            let mut row = json!({"title":title,"keys":keys,"checked":checked.as_bool()});
            if enabled.as_bool() {
                if kind == COREWEBVIEW2_CONTEXT_MENU_ITEM_KIND_SUBMENU {
                    if depth < 6 {
                        row["children"] =
                            Value::Array(self::items(&entry.Children()?, commands, depth + 1)?);
                    }
                } else {
                    let mut command = 0;
                    entry.CommandId(&mut command)?;
                    commands.push(command);
                    row["command"] = json!(command);
                }
            }
            items.push(row);
        }
    }
    Ok(items)
}

pub(super) fn attach(web: &ICoreWebView2, tag: Tag, prefs: Rc<RefCell<Value>>) -> Result<()> {
    let mut token = 0;
    unsafe {
        web.cast::<ICoreWebView2_11>()?.add_ContextMenuRequested(
            &ContextMenuRequestedEventHandler::create(Box::new(move |_, request| {
                let Some(request) = request else { return Ok(()) };
                if prefs.borrow()["behavior"]["nativeContextMenu"] == true {
                    return Ok(());
                }
                let mut commands = vec![];
                let Ok(rows) = items(&request.MenuItems()?, &mut commands, 0) else { return Ok(()) };
                if rows.is_empty() {
                    return Ok(());
                }
                let mut pos = POINT::default();
                request.Location(&mut pos)?;
                let deferral = request.GetDeferral()?;
                let menu = Menu { request, deferral, commands };
                menu.request.SetHandled(true)?;
                defer(move |a| {
                    let Some(w) = a.windows.get_mut(&tag.window) else { return };
                    if !w.prompts.is_empty() || !w.ready {
                        return;
                    }
                    let Some(bounds) = w.find(tag).and_then(|v| v.bounds) else { return };
                    w.context_menu = Some(menu);
                    w.show(json!({"cmd":"pageContext","items":rows,"x":bounds.left+pos.x,"y":bounds.top+pos.y}));
                });
                Ok(())
            })),
            &mut token,
        )
    }
}
