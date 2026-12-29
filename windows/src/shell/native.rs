//! Shell COM objects live on the thread that creates them.
use super::*;
use std::{
    collections::{BTreeMap, HashSet},
    mem::ManuallyDrop,
    path::PathBuf,
};
use windows::{
    Win32::{
        Foundation::{FILETIME, HANDLE, HWND, LPARAM, PROPERTYKEY, RPC_E_CHANGED_MODE},
        Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW},
        System::{
            Com::{
                StructuredStorage::{
                    PROPVARIANT, PROPVARIANT_0, PROPVARIANT_0_0, PROPVARIANT_0_0_0,
                },
                *,
            },
            Diagnostics::ToolHelp::*,
            Threading::*,
            Variant::VT_LPWSTR,
        },
        UI::{
            Shell::{
                PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow},
                *,
            },
            WindowsAndMessaging::*,
        },
    },
    core::{BOOL, GUID, HSTRING, Interface, Owned, PWSTR, Result as WinResult, w},
};

pub(super) struct Apartment(bool);
impl Drop for Apartment {
    fn drop(&mut self) {
        if self.0 {
            unsafe { CoUninitialize() }
        }
    }
}

pub(super) fn apartment() -> WinResult<Apartment> {
    let status = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    if status == RPC_E_CHANGED_MODE {
        return Ok(Apartment(false));
    }
    status.ok()?;
    Ok(Apartment(true))
}

pub(super) fn open(path: &Path) -> Result<(), String> {
    let _com = apartment().map_err(error)?;
    let result = unsafe {
        ShellExecuteW(
            None,
            w!("open"),
            &HSTRING::from(path),
            None,
            None,
            SW_SHOWNORMAL,
        )
    };
    if result.0 as isize <= 32 {
        Err(format!("Windows couldn’t open {}.", path.display()))
    } else {
        Ok(())
    }
}

pub(super) fn reveal(path: &Path) -> Result<(), String> {
    let _com = apartment().map_err(error)?;
    unsafe {
        let pidl = ILCreateFromPathW(&HSTRING::from(path));
        if pidl.is_null() {
            return Err("The shortcut is missing.".into());
        }
        let result = SHOpenFolderAndSelectItems(pidl, None, 0);
        ILFree(Some(pidl));
        result.map_err(error)
    }
}

pub(super) fn folder(id: &GUID) -> WinResult<PathBuf> {
    unsafe {
        let path = SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, None)?;
        let copy = path.to_hstring().to_os_string();
        CoTaskMemFree(Some(path.0.cast()));
        Ok(copy.into())
    }
}

const APP: GUID = GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3);
const SUMMARY: GUID = GUID::from_u128(0xf29f85e0_4ff9_1068_ab91_08002b27b3d9);

fn property(store: &IPropertyStore, fmtid: GUID, pid: u32, text: &str) -> WinResult<()> {
    // AppUserModel and Title require VT_LPWSTR. PROPVARIANT owns the
    // CoTaskMem string and clears it even if SetValue fails.
    let string = unsafe { SHStrDupW(&HSTRING::from(text))? };
    let value = PROPVARIANT {
        Anonymous: PROPVARIANT_0 {
            Anonymous: ManuallyDrop::new(PROPVARIANT_0_0 {
                vt: VT_LPWSTR,
                Anonymous: PROPVARIANT_0_0_0 { pwszVal: string },
                ..Default::default()
            }),
        },
    };
    unsafe { store.SetValue(&PROPERTYKEY { fmtid, pid }, &value) }
}

pub(super) fn link(
    program: &Path,
    args: &str,
    icon: Option<&Path>,
    app: Option<&str>,
    title: Option<&str>,
) -> WinResult<IShellLinkW> {
    unsafe {
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        link.SetPath(&HSTRING::from(program))?;
        link.SetArguments(&HSTRING::from(args))?;
        link.SetIconLocation(&HSTRING::from(icon.unwrap_or(program)), 0)?;
        let store = link.cast::<IPropertyStore>()?;
        if let Some(title) = title {
            property(&store, SUMMARY, 2, title)?;
        }
        if let Some(app) = app {
            property(&store, APP, 5, app)?;
        }
        store.Commit()?;
        Ok(link)
    }
}

pub(super) fn shortcut(
    path: &Path,
    program: &Path,
    id: &str,
    icon: Option<&Path>,
) -> WinResult<()> {
    let _com = apartment()?;
    let app = format!("Tuff.WebApp.{id}");
    let link = link(program, &format!("--app {id}"), icon, Some(&app), None)?;
    unsafe {
        link.cast::<IPersistFile>()?
            .Save(&HSTRING::from(path), true)
    }
}

pub(super) fn belongs_to(file: &Path, id: Uuid) -> WinResult<bool> {
    let _com = apartment()?;
    unsafe {
        let shortcut: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        shortcut
            .cast::<IPersistFile>()?
            .Load(&HSTRING::from(file), STGM_READ)?;
        let mut args = [0u16; 256];
        shortcut.GetArguments(&mut args)?;
        let end = args.iter().position(|c| *c == 0).unwrap_or(args.len());
        Ok(String::from_utf16_lossy(&args[..end])
            .eq_ignore_ascii_case(&format!("--app {}", id.simple())))
    }
}

/// Set per-window AppUserModel properties before showing the web app window.
/// Its pinned taskbar button reopens this profile through the same --app path.
pub fn identify(hwnd: HWND, data: &Path, app: &Value) {
    if cfg!(test) {
        return;
    }
    let Some(id) = text(&app["id"]).and_then(|s| Uuid::parse_str(s).ok()) else {
        return;
    };
    let id = id.simple().to_string();
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    let icon = data.join("Web Apps").join(&id).join("icon.ico");
    let icon = if icon.is_file() { &icon } else { &program };
    let store: WinResult<IPropertyStore> = unsafe { SHGetPropertyStoreForWindow(hwnd) };
    if let Ok(store) = store {
        let _ = property(
            &store,
            APP,
            2,
            &format!("\"{}\" --app {id}", program.display()),
        );
        let _ = property(&store, APP, 3, &icon.to_string_lossy());
        let _ = property(&store, APP, 4, text(&app["name"]).unwrap_or("Web App"));
        let _ = property(&store, APP, 5, &format!("Tuff.WebApp.{id}"));
    }
}

fn created(handle: HANDLE) -> Option<u64> {
    let [mut start, mut end, mut kernel, mut user] = [FILETIME::default(); 4];
    unsafe { GetProcessTimes(handle, &mut start, &mut end, &mut kernel, &mut user) }.ok()?;
    Some((u64::from(start.dwHighDateTime) << 32) | u64::from(start.dwLowDateTime))
}

fn image_path(pid: u32, before: Option<u64>) -> Option<String> {
    unsafe {
        let process = Owned::new(OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?);
        if let Some(limit) = before
            && created(*process)? > limit
        {
            return None;
        }
        let mut path = vec![0u16; 32768];
        let mut length = path.len() as u32;
        QueryFullProcessImageNameW(
            *process,
            PROCESS_NAME_WIN32,
            PWSTR(path.as_mut_ptr()),
            &mut length,
        )
        .ok()?;
        Some(String::from_utf16_lossy(&path[..length as usize]))
    }
}

/// Capture this in the launching process, before forwarding its links. A PID
/// reused since Tuff started cannot identify the program that launched it.
pub fn sender() -> Option<String> {
    unsafe {
        let snapshot = Owned::new(CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0).ok()?);
        let mut entry = PROCESSENTRY32W {
            dwSize: size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        Process32FirstW(*snapshot, &mut entry).ok()?;
        loop {
            if entry.th32ProcessID == std::process::id() {
                return image_path(
                    entry.th32ParentProcessID,
                    Some(created(GetCurrentProcess())?),
                );
            }
            Process32NextW(*snapshot, &mut entry).ok()?;
        }
    }
}

pub(super) fn description(path: &Path) -> Option<String> {
    let path = HSTRING::from(path);
    unsafe {
        let size = GetFileVersionInfoSizeW(&path, None);
        if size == 0 || size > 8 * 1024 * 1024 {
            return None;
        }
        let mut block = vec![0u32; (size as usize).div_ceil(4)];
        GetFileVersionInfoW(&path, None, size, block.as_mut_ptr().cast()).ok()?;
        // VerQueryValue returns pointers into block, each valid until it drops.
        let mut ptr = std::ptr::null_mut();
        let mut len = 0;
        if !VerQueryValueW(
            block.as_ptr().cast(),
            w!(r"\VarFileInfo\Translation"),
            &mut ptr,
            &mut len,
        )
        .as_bool()
            || len < 4
        {
            return None;
        }
        let pair = std::slice::from_raw_parts(ptr.cast::<u16>(), 2);
        let query = format!(
            r"\StringFileInfo\{:04x}{:04x}\FileDescription",
            pair[0], pair[1]
        );
        if !VerQueryValueW(
            block.as_ptr().cast(),
            &HSTRING::from(query),
            &mut ptr,
            &mut len,
        )
        .as_bool()
            || len == 0
        {
            return None;
        }
        let name =
            String::from_utf16_lossy(std::slice::from_raw_parts(ptr.cast::<u16>(), len as usize));
        let name = name.trim_end_matches('\0').trim();
        (!name.is_empty()).then(|| name.to_string())
    }
}

pub(super) fn apps() -> Value {
    unsafe extern "system" fn visit(hwnd: HWND, context: LPARAM) -> BOOL {
        unsafe {
            if IsWindowVisible(hwnd).as_bool() && GetWindowTextLengthW(hwnd) != 0 {
                let mut pid = 0;
                GetWindowThreadProcessId(hwnd, Some(&mut pid));
                if pid != std::process::id() {
                    (*(context.0 as *mut HashSet<u32>)).insert(pid);
                }
            }
        }
        BOOL(1)
    }
    let mut pids = HashSet::<u32>::new();
    // EnumWindows invokes visit synchronously on this thread.
    unsafe {
        let _ = EnumWindows(
            Some(visit),
            LPARAM((&mut pids as *mut HashSet<u32>) as isize),
        );
    }
    let mut names = BTreeMap::new();
    for pid in pids {
        let Some(path) = image_path(pid, None) else {
            continue;
        };
        let path = Path::new(&path);
        if let Some(name) =
            description(path).or_else(|| path.file_stem().map(|s| s.to_string_lossy().into_owned()))
        {
            names.insert(name.to_lowercase(), json!({"name":name,"isRunning":true}));
        }
    }
    let mut folders: Vec<_> = [&FOLDERID_Programs, &FOLDERID_CommonPrograms]
        .into_iter()
        .filter_map(|id| folder(id).ok())
        .collect();
    while let Some(dir) = folders.pop() {
        let Ok(entries) = fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(kind) = entry.file_type() else {
                continue;
            };
            let path = entry.path();
            if kind.is_dir() {
                folders.push(path);
            } else if kind.is_file()
                && path
                    .extension()
                    .is_some_and(|e| e.eq_ignore_ascii_case("lnk"))
                && let Some(name) = path.file_stem()
            {
                let name = name.to_string_lossy();
                let key = name.to_lowercase();
                if !key.contains("uninstall") {
                    names
                        .entry(key)
                        .or_insert_with(|| json!({"name":name,"isRunning":false}));
                }
            }
        }
    }
    Value::Array(names.into_values().collect())
}
