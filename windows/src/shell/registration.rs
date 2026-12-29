//! Per-user registration. The default is chosen exclusively by Windows Settings.
use super::*;
use windows::Win32::UI::Shell::{SHCNE_ASSOCCHANGED, SHCNF_IDLIST, SHChangeNotify};
use winreg::{
    RegKey,
    enums::{HKEY_CURRENT_USER, KEY_SET_VALUE},
};

const NAME: &str = if cfg!(debug_assertions) {
    "Tuff (Debug)"
} else {
    "Tuff"
};
const KIND: &str = if cfg!(debug_assertions) {
    "TuffDebugHTML"
} else {
    "TuffHTML"
};
const LIST: &str = r"Software\RegisteredApplications";

fn client() -> String {
    format!(r"Software\Clients\StartMenuInternet\{NAME}")
}
fn class() -> String {
    format!(r"Software\Classes\{KIND}")
}
fn command(program: &Path) -> String {
    format!("\"{}\" --open \"%1\"", program.display())
}

fn known() -> Option<String> {
    RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey(format!(r"{}\shell\open\command", class()))
        .ok()?
        .get_value("")
        .ok()
}

pub(super) fn is_default() -> bool {
    let root = r"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https";
    let user = RegKey::predef(HKEY_CURRENT_USER);
    [r"UserChoiceLatest\ProgId", "UserChoice"]
        .iter()
        .find_map(|key| {
            user.open_subkey(format!(r"{root}\{key}"))
                .ok()?
                .get_value::<String, _>("ProgId")
                .ok()
        })
        .is_some_and(|choice| choice.eq_ignore_ascii_case(KIND))
}

fn notify() {
    unsafe { SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, None, None) };
}

fn register(program: &Path) -> std::io::Result<()> {
    let user = RegKey::predef(HKEY_CURRENT_USER);
    let icon = format!("{},0", program.display());
    let doc = user.create_subkey(class())?.0;
    doc.set_value("", &"Tuff Document")?;
    doc.set_value("URL Protocol", &"")?;
    doc.create_subkey("DefaultIcon")?.0.set_value("", &icon)?;
    doc.create_subkey(r"shell\open\command")?
        .0
        .set_value("", &command(program))?;
    let app = doc.create_subkey("Application")?.0;
    app.set_value("ApplicationName", &NAME)?;
    app.set_value("ApplicationIcon", &icon)?;

    let browser = user.create_subkey(client())?.0;
    browser.set_value("", &NAME)?;
    browser
        .create_subkey("DefaultIcon")?
        .0
        .set_value("", &icon)?;
    browser
        .create_subkey(r"shell\open\command")?
        .0
        .set_value("", &format!("\"{}\"", program.display()))?;
    let caps = browser.create_subkey("Capabilities")?.0;
    caps.set_value("ApplicationName", &NAME)?;
    caps.set_value("ApplicationDescription", &"A fast, private web browser.")?;
    caps.set_value("ApplicationIcon", &icon)?;
    let protocols = caps.create_subkey("URLAssociations")?.0;
    for name in ["http", "https", "magnet"] {
        protocols.set_value(name, &KIND)?;
    }
    let files = caps.create_subkey("FileAssociations")?.0;
    for name in [".htm", ".html", ".xhtml", ".pdf", ".torrent"] {
        files.set_value(name, &KIND)?;
    }
    user.create_subkey(LIST)?
        .0
        .set_value(NAME, &format!(r"{}\Capabilities", client()))?;
    notify();
    Ok(())
}

pub(super) fn choose() -> Answer {
    let program = std::env::current_exe().map_err(error)?;
    register(&program).map_err(error)?;
    let name = url::form_urlencoded::byte_serialize(NAME.as_bytes())
        .collect::<String>()
        .replace('+', "%20");
    native::open(Path::new(&format!(
        "ms-settings:defaultapps?registeredAppUser={name}"
    )))?;
    Ok(Value::Null)
}

pub(super) fn refresh() {
    if let (Some(old), Ok(program)) = (known(), std::env::current_exe())
        && old != command(&program)
    {
        let _ = register(&program);
    }
}

pub(super) fn forget() {
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    if known().as_deref() != Some(&command(&program)) {
        return;
    }
    let user = RegKey::predef(HKEY_CURRENT_USER);
    if let Ok(list) = user.open_subkey_with_flags(LIST, KEY_SET_VALUE) {
        let _ = list.delete_value(NAME);
    }
    let _ = user.delete_subkey_all(client());
    let _ = user.delete_subkey_all(class());
    notify();
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn quotes_program_and_keeps_input_in_link_mode() {
        assert_eq!(
            command(Path::new(r"C:\Program Files\Tuff.exe")),
            r#""C:\Program Files\Tuff.exe" --open "%1""#
        );
    }
}
