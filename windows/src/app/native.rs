use super::*;
use windows::{
    Win32::{
        Foundation::{HINSTANCE, LPARAM, LRESULT, WPARAM},
        Graphics::Gdi::*,
        System::{LibraryLoader::GetModuleHandleW, Threading::*},
        UI::Input::KeyboardAndMouse::GetKeyState,
    },
    core::{PCWSTR, Result, w},
};

pub fn wait_after(args: &mut Vec<String>) {
    if args.first().is_some_and(|v| v == "--after")
        && let Some(pid) = args.get(1).and_then(|s| s.parse().ok())
    {
        unsafe {
            if let Ok(handle) = OpenProcess(PROCESS_SYNCHRONIZE, false, pid) {
                WaitForSingleObject(handle, 30000);
                let _ = windows::Win32::Foundation::CloseHandle(handle);
            }
        }
        args.drain(..2);
    }
}

pub fn keys(v: u32) -> Option<String> {
    let down = |key| unsafe { GetKeyState(key) < 0 };
    let (ctrl, alt, shift) = (down(17), down(18), down(16));
    if ctrl && alt {
        return None;
    }
    let key = match v {
        48..=57 | 65..=90 => char::from_u32(v)?.to_string(),
        96..=105 => format!("NumPad{}", v - 96),
        112..=123 => format!("F{}", v - 111),
        _ => match v {
            9 => "Tab",
            27 => "Escape",
            46 => "Delete",
            33 => "PageUp",
            34 => "PageDown",
            37 => "Left",
            38 => "Up",
            39 => "Right",
            40 => "Down",
            13 => "Enter",
            107 => "Add",
            109 => "Subtract",
            166 => "BrowserBack",
            167 => "BrowserForward",
            187 => "=",
            189 => "-",
            188 => ",",
            190 => ".",
            191 => "/",
            220 => "\\",
            219 => "[",
            221 => "]",
            186 => ";",
            222 => "'",
            192 => "\x60",
            _ => return None,
        }
        .into(),
    };
    if !ctrl && !alt && !matches!(v, 112..=123 | 166 | 167 | 27) {
        return None;
    }
    Some(format!(
        "{}{}{}{}",
        if ctrl { "Ctrl+" } else { "" },
        if alt { "Alt+" } else { "" },
        if shift { "Shift+" } else { "" },
        key
    ))
}

const CLASS: PCWSTR = w!("TuffWindow");
pub fn register() -> Result<()> {
    unsafe {
        let instance = HINSTANCE(GetModuleHandleW(None)?.0);
        let class = WNDCLASSW {
            hInstance: instance,
            lpszClassName: CLASS,
            lpfnWndProc: Some(procedure),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            hIcon: LoadIconW(Some(instance), PCWSTR(std::ptr::without_provenance(1)))
                .unwrap_or_default(),
            hbrBackground: HBRUSH(GetStockObject(BLACK_BRUSH).0),
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            return Err(windows::core::Error::from_thread());
        }
    }
    Ok(())
}

pub fn create(placement: &str) -> Result<HWND> {
    unsafe {
        let mut x = CW_USEDEFAULT;
        let mut y = CW_USEDEFAULT;
        let (mut width, mut height) = (
            GetSystemMetrics(SM_CXSCREEN) * 4 / 5,
            GetSystemMetrics(SM_CYSCREEN) * 4 / 5,
        );
        if let Some([a, b, w, h]) = placement
            .trim_end_matches(" max")
            .split(',')
            .map(str::parse::<i32>)
            .collect::<std::result::Result<Vec<_>, _>>()
            .ok()
            .and_then(|v| <[i32; 4]>::try_from(v).ok())
            && (360..32768).contains(&w)
            && (240..32768).contains(&h)
        {
            let rect = RECT {
                left: a,
                top: b,
                right: a.saturating_add(w),
                bottom: b.saturating_add(h),
            };
            if !MonitorFromRect(&rect, MONITOR_DEFAULTTONULL).is_invalid() {
                (x, y, width, height) = (a, b, w, h);
            }
        }
        let hwnd = CreateWindowExW(
            Default::default(),
            CLASS,
            w!("Tuff"),
            WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
            x,
            y,
            width,
            height,
            None,
            None,
            Some(HINSTANCE(GetModuleHandleW(None)?.0)),
            None,
        )?;
        let _ = ShowWindow(
            hwnd,
            if placement.ends_with(" max") {
                SW_MAXIMIZE
            } else {
                SW_SHOW
            },
        );
        Ok(hwnd)
    }
}

/// WebView2 inserts new controllers behind existing siblings. Give the
/// full-window chrome its own parent so we can keep it behind every page
/// without relying on the runtime's private window classes or handles.
pub fn chrome_host(window: HWND) -> Result<HWND> {
    let r = client(window);
    unsafe {
        CreateWindowExW(
            Default::default(),
            w!("STATIC"),
            PCWSTR::null(),
            WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN | WS_CLIPSIBLINGS,
            0,
            0,
            r.right,
            r.bottom,
            Some(window),
            None,
            Some(HINSTANCE(GetModuleHandleW(None)?.0)),
            None,
        )
    }
}

pub fn place_chrome(host: HWND, client: RECT) {
    unsafe {
        let _ = SetWindowPos(
            host,
            Some(HWND_BOTTOM),
            0,
            0,
            client.right,
            client.bottom,
            SWP_NOACTIVATE | SWP_NOMOVE,
        );
    }
}

#[cfg(debug_assertions)]
pub fn pane_in_front(window: HWND, chrome: HWND, r: RECT) -> bool {
    let center = windows::Win32::Foundation::POINT {
        x: r.left.midpoint(r.right),
        y: r.top.midpoint(r.bottom),
    };
    let hit =
        unsafe { ChildWindowFromPointEx(window, center, CWP_SKIPINVISIBLE | CWP_SKIPDISABLED) };
    !hit.is_invalid() && hit != window && hit != chrome
}

pub fn placement(hwnd: HWND) -> Option<String> {
    let mut p = WINDOWPLACEMENT {
        length: std::mem::size_of::<WINDOWPLACEMENT>() as u32,
        ..Default::default()
    };
    unsafe { GetWindowPlacement(hwnd, &mut p).ok()? }
    let r = p.rcNormalPosition;
    Some(format!(
        "{},{},{},{}{}",
        r.left,
        r.top,
        r.right - r.left,
        r.bottom - r.top,
        if p.showCmd == SW_MAXIMIZE.0 as u32 {
            " max"
        } else {
            ""
        }
    ))
}

pub fn client(hwnd: HWND) -> RECT {
    let mut r = RECT::default();
    unsafe {
        let _ = GetClientRect(hwnd, &mut r);
    }
    r
}

pub fn show(hwnd: HWND, cmd: &str) {
    unsafe {
        match cmd {
            "minimize" => {
                let _ = ShowWindow(hwnd, SW_MINIMIZE);
            }
            "maximize" => {
                let _ = ShowWindow(
                    hwnd,
                    if IsZoomed(hwnd).as_bool() {
                        SW_RESTORE
                    } else {
                        SW_MAXIMIZE
                    },
                );
            }
            _ => {
                if IsIconic(hwnd).as_bool() {
                    let _ = ShowWindow(hwnd, SW_RESTORE);
                }
                let _ = SetForegroundWindow(hwnd);
            }
        }
    }
}

pub fn full_screen(window: &mut Window) {
    let hwnd = window.hwnd;
    unsafe {
        let style = GetWindowLongW(hwnd, GWL_STYLE);
        if let Some(p) = window.restore.take() {
            SetWindowLongW(hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW.0 as i32);
            let _ = SetWindowPlacement(hwnd, &p);
            let _ = SetWindowPos(
                hwnd,
                None,
                0,
                0,
                0,
                0,
                SWP_FRAMECHANGED | SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER,
            );
        } else {
            let mut p = WINDOWPLACEMENT {
                length: std::mem::size_of::<WINDOWPLACEMENT>() as u32,
                ..Default::default()
            };
            let mut m = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetWindowPlacement(hwnd, &mut p).is_ok()
                && GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut m)
                    .as_bool()
            {
                window.restore = Some(p);
                let r = m.rcMonitor;
                SetWindowLongW(hwnd, GWL_STYLE, style & !(WS_OVERLAPPEDWINDOW.0 as i32));
                let _ = SetWindowPos(
                    hwnd,
                    None,
                    r.left,
                    r.top,
                    r.right - r.left,
                    r.bottom - r.top,
                    SWP_FRAMECHANGED | SWP_NOZORDER,
                );
            }
        }
    }
}

unsafe extern "system" fn procedure(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    let key = hwnd.0 as usize;
    match msg {
        WM_SIZE | WM_MOVE => defer(move |app| {
            if let Some(window) = app.windows.get_mut(&key) {
                window.resize();
                app.save_soon();
            }
        }),
        WM_DPICHANGED => {
            let r = unsafe { *(l.0 as *const RECT) };
            unsafe {
                let _ = SetWindowPos(
                    hwnd,
                    None,
                    r.left,
                    r.top,
                    r.right - r.left,
                    r.bottom - r.top,
                    SWP_NOZORDER | SWP_NOACTIVATE,
                );
            }
        }
        WM_ACTIVATE if w.0 & 65535 != 0 => defer(move |app| {
            if let Some(w) = app.windows.get(&key) {
                app.active = key;
                if !w.private && w.app.is_none() {
                    app.usage.update(&app.storage.data, &app.settings);
                }
            }
        }),
        WM_CLOSE => {
            defer(move |app| app.command(key, json!({"cmd":"closeWindow"})));
            return LRESULT(0);
        }
        WM_POWERBROADCAST if w.0 == 18 => defer(|app| app.downloads.event("woke", &json!({}))),
        WM_ENDSESSION if w.0 != 0 => defer(|app| app.exit = true),
        _ => {}
    }
    unsafe { DefWindowProcW(hwnd, msg, w, l) }
}

pub fn pump(app: &mut App) -> Result<()> {
    unsafe {
        let timer = SetTimer(None, 0, 80, None);
        if timer == 0 {
            return Err(windows::core::Error::from_thread());
        }
        let mut msg = MSG::default();
        while !app.exit {
            let result = GetMessageW(&mut msg, None, 0, 0);
            if result.0 < 0 {
                return Err(windows::core::Error::from_thread());
            }
            if !result.as_bool() {
                break;
            }
            if msg.message == WM_TIMER && msg.hwnd.is_invalid() && msg.wParam.0 == timer {
                app.tick();
            } else {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            while let Some(job) = JOBS.with_borrow_mut(|q| q.pop_front()) {
                job(app);
            }
            app.render();
        }
        let _ = KillTimer(None, timer);
        Ok(())
    }
}

use windows::{
    ApplicationModel::DataTransfer::{DataRequestedEventArgs, DataTransferManager},
    Foundation::{TypedEventHandler, Uri},
    Win32::UI::Shell::IDataTransferManagerInterop,
};

/// The Windows share sheet requests the link asynchronously after it opens.
pub(super) struct Share(DataTransferManager, i64);
impl Drop for Share {
    fn drop(&mut self) {
        let _ = self.0.RemoveDataRequested(self.1);
    }
}

pub(super) fn share(hwnd: HWND, title: &str, address: &str) -> Result<Share> {
    let api = windows::core::factory::<DataTransferManager, IDataTransferManagerInterop>()?;
    let manager: DataTransferManager = unsafe { api.GetForWindow(hwnd)? };
    let title = HSTRING::from(if title.is_empty() { address } else { title });
    let url = HSTRING::from(address);
    let handler =
        TypedEventHandler::<DataTransferManager, DataRequestedEventArgs>::new(move |_, args| {
            let data = args.ok()?.Request()?.Data()?;
            data.Properties()?.SetTitle(&title)?;
            data.SetWebLink(&Uri::CreateUri(&url)?)
        });
    let token = manager.DataRequested(&handler)?;
    let registered = Share(manager, token);
    unsafe {
        api.ShowShareUIForWindow(hwnd)?;
    }
    Ok(registered)
}
