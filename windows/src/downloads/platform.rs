use std::path::{Path, PathBuf};

pub(super) fn from_core(s: &str) -> PathBuf {
    // Foundation may return a file URL path with a slash before the drive.
    let s = if s.starts_with('/') && s.as_bytes().get(2) == Some(&b':') {
        &s[1..]
    } else {
        s
    };
    PathBuf::from(s.replace('/', r"\"))
}

#[cfg(windows)]
pub(super) use native::*;

#[cfg(windows)]
mod native {
    use super::*;
    use std::{fs::File, io::Read, os::windows::ffi::OsStrExt};
    use windows::{
        Win32::{
            Security::Cryptography::*,
            UI::{Shell::*, WindowsAndMessaging::SW_SHOWNORMAL},
        },
        core::{HSTRING, PCWSTR},
    };

    pub fn pick_file() -> Option<PathBuf> {
        rfd::FileDialog::new().pick_file()
    }
    pub fn folder() -> Option<PathBuf> {
        rfd::FileDialog::new().pick_folder()
    }
    pub fn open_torrents() -> Vec<PathBuf> {
        rfd::FileDialog::new()
            .add_filter("Torrent files", &["torrent"])
            .pick_files()
            .unwrap_or_default()
    }

    pub fn save_file(path: &Path) -> Option<PathBuf> {
        let mut picker = rfd::FileDialog::new().set_file_name(path.file_name()?.to_string_lossy());
        if let Some(parent) = path.parent() {
            picker = picker.set_directory(parent);
        }
        picker.save_file()
    }

    pub fn with_extension(name: String, mime: &str) -> String {
        if mime.is_empty()
            || mime == "application/octet-stream"
            || mime.contains(['\\', '\0'])
            || !matches!(
                super::super::extension(Path::new(&name)).as_str(),
                "" | "php" | "aspx" | "ashx" | "cgi"
            )
        {
            return name;
        }
        let classes = winreg::RegKey::predef(winreg::enums::HKEY_CLASSES_ROOT);
        if let Ok(suffix) = classes
            .open_subkey(format!(r"MIME\Database\Content Type\{mime}"))
            .and_then(|key| key.get_value::<String, _>("Extension"))
        {
            let ext = suffix.trim_start_matches('.');
            if !ext.is_empty() && ext.chars().all(|c| c.is_ascii_alphanumeric()) {
                return Path::new(&name)
                    .with_extension(ext)
                    .to_string_lossy()
                    .into_owned();
            }
        }
        name
    }

    pub fn copy(value: &str) -> Result<(), String> {
        arboard::Clipboard::new()
            .and_then(|mut clipboard| clipboard.set_text(value.to_string()))
            .map_err(|e| e.to_string())
    }

    pub fn mark(path: &Path, url: &str) {
        let mut stream = path.as_os_str().to_owned();
        stream.push(":Zone.Identifier");
        let url = url.replace(['\n', '\r'], "");
        let _ = std::fs::write(
            stream,
            format!("[ZoneTransfer]\r\nZoneId=3\r\nHostUrl={url}\r\n"),
        );
    }

    pub fn open(path: &Path) -> Result<(), String> {
        if !path.exists() {
            return Err("File not found".into());
        }
        execute(HSTRING::from(path.as_os_str()))
    }

    pub fn other(magnet: bool) -> Option<String> {
        let kind = HSTRING::from(if magnet { "magnet" } else { ".torrent" });
        let query = |field| {
            let mut data = [0u16; 1024];
            let mut length = data.len() as u32;
            let status = unsafe {
                AssocQueryStringW(
                    ASSOCF_INIT_IGNOREUNKNOWN,
                    field,
                    &kind,
                    PCWSTR::null(),
                    Some(windows::core::PWSTR(data.as_mut_ptr())),
                    &mut length,
                )
            };
            if status.0 != 0 || length <= 1 || length as usize > data.len() {
                return None;
            }
            Some(String::from_utf16_lossy(&data[..length as usize - 1]))
        };
        let executable = query(ASSOCSTR_EXECUTABLE)?;
        let name = Path::new(&executable).file_stem()?.to_str()?;
        if name.to_ascii_lowercase().starts_with("tuff") {
            return None;
        }
        Some(query(ASSOCSTR_FRIENDLYAPPNAME).unwrap_or_else(|| name.into()))
    }

    pub fn hand_over(value: &str) -> Result<(), String> {
        execute(HSTRING::from(value))
    }

    fn execute(file: HSTRING) -> Result<(), String> {
        let result = unsafe {
            ShellExecuteW(
                None,
                PCWSTR::null(),
                &file,
                PCWSTR::null(),
                PCWSTR::null(),
                SW_SHOWNORMAL,
            )
        };
        if result.0 as usize <= 32 {
            return Err("Couldn’t open the file".into());
        }
        Ok(())
    }

    pub fn reveal(path: &Path) -> Result<(), String> {
        if !path.exists() {
            return open(path.parent().ok_or("File not found")?);
        }
        std::process::Command::new("explorer.exe")
            .arg("/select,")
            .arg(path)
            .spawn()
            .map(|_| ())
            .map_err(|e| e.to_string())
    }

    pub fn recycle(path: &Path) -> Result<(), String> {
        if !path.exists() {
            return Ok(());
        }
        if !path.is_absolute() || path.parent().is_none() {
            return Err("Invalid path".into());
        }
        // SHFileOperation takes a double-NUL-terminated list. Keep Windows'
        // extra warning if the volume doesn't support the Recycle Bin.
        let wide: Vec<_> = path.as_os_str().encode_wide().chain([0, 0]).collect();
        let mut operation = SHFILEOPSTRUCTW {
            wFunc: FO_DELETE,
            pFrom: PCWSTR(wide.as_ptr()),
            fFlags: (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_WANTNUKEWARNING | FOF_SILENT).0
                as u16,
            ..Default::default()
        };
        if unsafe { SHFileOperationW(&mut operation) } != 0
            || operation.fAnyOperationsAborted.as_bool()
        {
            return Err("Couldn’t move the file to the Recycle Bin".into());
        }
        Ok(())
    }

    pub fn checksum(path: &Path, kind: &str) -> Result<String, String> {
        let (algorithm, n) = match kind {
            "md5" => (BCRYPT_MD5_ALG_HANDLE, 16),
            "sha1" => (BCRYPT_SHA1_ALG_HANDLE, 20),
            _ => (BCRYPT_SHA256_ALG_HANDLE, 32),
        };
        let mut file = File::open(path).map_err(|e| e.to_string())?;
        let mut handle = BCRYPT_HASH_HANDLE::default();
        unsafe { BCryptCreateHash(algorithm, &mut handle, None, None, 0) }
            .ok()
            .map_err(|e| e.to_string())?;
        let result = (|| {
            let mut bytes = vec![0; 128 * 1024];
            let mut hash = vec![0; n];
            loop {
                let size = file.read(&mut bytes).map_err(|e| e.to_string())?;
                if size == 0 {
                    break;
                }
                unsafe { BCryptHashData(handle, &bytes[..size], 0) }
                    .ok()
                    .map_err(|e| e.to_string())?;
            }
            unsafe { BCryptFinishHash(handle, &mut hash, 0) }
                .ok()
                .map_err(|e| e.to_string())?;
            Ok(hash.iter().map(|b| format!("{b:02x}")).collect())
        })();
        let _ = unsafe { BCryptDestroyHash(handle) };
        result
    }
}

// The transfer and page protocol are also tested on non-Windows hosts.
#[cfg(not(windows))]
pub(super) use unsupported::*;
#[cfg(not(windows))]
mod unsupported {
    use super::*;
    pub fn pick_file() -> Option<PathBuf> {
        None
    }
    pub fn folder() -> Option<PathBuf> {
        None
    }
    pub fn open_torrents() -> Vec<PathBuf> {
        vec![]
    }
    pub fn save_file(_: &Path) -> Option<PathBuf> {
        None
    }
    pub fn with_extension(name: String, _: &str) -> String {
        name
    }
    pub fn mark(_: &Path, _: &str) {}
    pub fn open(_: &Path) -> Result<(), String> {
        Err("Requires Windows".into())
    }
    pub fn reveal(path: &Path) -> Result<(), String> {
        open(path)
    }
    pub fn recycle(path: &Path) -> Result<(), String> {
        open(path)
    }
    pub fn copy(_: &str) -> Result<(), String> {
        Err("Requires Windows".into())
    }
    pub fn other(_: bool) -> Option<String> {
        None
    }
    pub fn hand_over(_: &str) -> Result<(), String> {
        Err("Requires Windows".into())
    }
    pub fn checksum(_: &Path, _: &str) -> Result<String, String> {
        Err("Requires Windows".into())
    }
}
