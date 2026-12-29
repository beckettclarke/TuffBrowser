//! Only display faults Windows attributed to the executables in this installation.
//! Discard paths and free-form event data before returning to Settings.
use super::*;
use regex::Regex;
use std::sync::LazyLock;

fn report(xml: &str, app: &Path, core: &Path) -> Option<Value> {
    static TIME: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"<TimeCreated\s+SystemTime=['"]([^'"]+)['"]"#).unwrap());
    static DATA: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"<Data(?:\s[^>]*)?>([^<]*)</Data>").unwrap());
    let date = chrono::DateTime::parse_from_rfc3339(TIME.captures(xml)?.get(1)?.as_str()).ok()?;
    // Application Error, event 1000. Only take well-formed numeric fields
    // and a module basename. Never include the raw XML or exception message.
    let fields: Vec<_> = DATA
        .captures_iter(xml)
        .filter_map(|c| c.get(1).map(|s| s.as_str()))
        .take(11)
        .collect();
    let path = fields.get(10)?.replace("&apos;", "'").replace("&amp;", "&");
    let executable = if path.eq_ignore_ascii_case(&app.to_string_lossy()) {
        "Tuff"
    } else if path.eq_ignore_ascii_case(&core.to_string_lossy()) {
        "tuff-core"
    } else {
        return None;
    };
    let module = fields[3];
    let module = if module.len() <= 100
        && module
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b".-_".contains(&c))
        && [".exe", ".dll"]
            .iter()
            .any(|ext| module.to_lowercase().ends_with(ext))
    {
        module
    } else {
        "unknown module"
    };
    let code = u32::from_str_radix(fields[6].trim_start_matches("0x"), 16).ok()?;
    let offset = u64::from_str_radix(fields[7].trim_start_matches("0x"), 16).ok()?;
    let version = fields[1];
    if version.len() > 48 || !version.bytes().all(|c| c.is_ascii_digit() || c == b'.') {
        return None;
    }
    let time = date
        .with_timezone(&chrono::Local)
        .format("%Y-%m-%d %H:%M:%S %:z")
        .to_string();
    let summary = format!("{executable} {version} · 0x{code:08x} in {module} + 0x{offset:x}");
    Some(json!({"time":time,"summary":summary,"arch":std::env::consts::ARCH}))
}

#[cfg(windows)]
pub(super) fn load() -> Answer {
    use windows_sys::{Win32::System::EventLog::*, core::w};
    struct Handle(EVT_HANDLE);
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe {
                EvtClose(self.0);
            }
        }
    }
    let exe = std::env::current_exe().map_err(error)?;
    let core = crate::core::Process::executable();
    let query = w!(
        "*[System[Provider[@Name='Application Error'] and EventID=1000] and EventData[Data='Tuff.exe' or Data='tuff-core.exe']]"
    );
    let mut reports = vec![];
    unsafe {
        let stream = EvtQuery(
            0,
            w!("Application"),
            query,
            EvtQueryChannelPath | EvtQueryReverseDirection,
        );
        if stream == 0 {
            return Err(error(std::io::Error::last_os_error()));
        }
        let stream = Handle(stream);
        let mut xml = vec![0u16; 65536];
        for _ in 0..60 {
            let (mut event, mut count) = (0, 0);
            if EvtNext(stream.0, 1, &mut event, 2000, 0, &mut count) == 0 || count != 1 {
                break;
            }
            let event = Handle(event);
            let (mut size, mut properties) = (0, 0);
            if EvtRender(
                0,
                event.0,
                EvtRenderEventXml,
                (xml.len() * 2) as u32,
                xml.as_mut_ptr().cast(),
                &mut size,
                &mut properties,
            ) != 0
                && let Some(row) = report(
                    &String::from_utf16_lossy(&xml[..size as usize / 2]),
                    &exe,
                    &core,
                )
            {
                reports.push(row);
                if reports.len() >= 3 {
                    break;
                }
            }
        }
    }
    Ok(Value::Array(reports))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reports_match_only_our_build_and_exclude_paths_and_unrelated_data() {
        let exe = Path::new(r"C:\Users\Alex\Tuff.exe");
        let core = Path::new(r"C:\Users\Alex\core\tuff-core.exe");
        let xml = r#"<Event><TimeCreated SystemTime="2026-12-25T12:30:00.234Z"/><EventData><Data Name="AppName">Tuff.exe</Data><Data>1.1.1</Data><Data>abcd</Data><Data>example.dll</Data><Data>0</Data><Data>0</Data><Data>c0000005</Data><Data>0000a9</Data><Data>456</Data><Data>0</Data><Data>C:\Users\Alex\Tuff.exe</Data><Data>https://private.test/</Data></EventData></Event>"#;
        let kept = report(xml, exe, core).unwrap().to_string();
        assert!(kept.contains("example.dll + 0xa9"));
        assert!(!kept.contains("Alex") && !kept.contains("private"));
        assert!(report(&xml.replace("Alex", "Elsewhere"), exe, core).is_none());
        assert!(report(&xml.replace("c0000005", "unexpected"), exe, core).is_none());
        assert!(
            report(
                &xml.replace("example.dll", r"C:\Users\Alex\secret.dll"),
                exe,
                core
            )
            .unwrap()["summary"]
                .as_str()
                .unwrap()
                .contains("unknown module")
        );
    }
}
