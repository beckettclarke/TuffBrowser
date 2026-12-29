//! WebView2 calls and GDI work run on the window's thread. Only byte buffers
//! cross over to the PNG worker, never a COM interface or GDI handle.
use super::{DebugScript, Pending, Reply, Step, picture::Picture, script_result};
use serde_json::{Value, json};
use std::{
    env,
    path::Path,
    ptr,
    sync::mpsc::{self, Receiver},
    thread,
    time::{Duration, Instant},
};
use webview2_com::{
    CallDevToolsProtocolMethodCompletedHandler, CapturePreviewCompletedHandler,
    Microsoft::Web::WebView2::Win32::{
        COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, ICoreWebView2,
    },
};
use windows::{
    Win32::{
        Foundation::{HWND, RECT},
        Graphics::Gdi::{
            BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, CreateDIBSection, DIB_RGB_COLORS,
            DeleteDC, GdiFlush, SelectObject,
        },
        Storage::Xps::{PRINT_WINDOW_FLAGS, PrintWindow},
        System::Com::{IStream, STREAM_SEEK_END, STREAM_SEEK_SET},
        UI::{
            Shell::SHCreateMemStream,
            WindowsAndMessaging::{GetWindowRect, PW_RENDERFULLCONTENT},
        },
    },
    core::{HSTRING, Owned, w},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

pub(super) struct Views {
    chrome: ICoreWebView2,
    pages: Vec<(ICoreWebView2, RECT)>,
}

impl DebugScript {
    pub fn set_views(&mut self, chrome: &ICoreWebView2, pages: &[(&ICoreWebView2, RECT)]) {
        if self.active {
            self.views = Some(Views {
                chrome: chrome.clone(),
                pages: pages
                    .iter()
                    .map(|&(page, rect)| (page.clone(), rect))
                    .collect(),
            });
        }
    }

    pub fn tick(
        &mut self,
        hwnd: HWND,
        selected: Option<&ICoreWebView2>,
        state: &Value,
    ) -> Option<Value> {
        let views = self.views.take();
        let now = Instant::now();
        let result = match self.advance(now, selected.is_some(), state)? {
            Step::Host(action) => return Some(action),
            Step::JavaScript(script) => execute(selected, &script, false),
            Step::Evaluate(script) => execute(selected, &script, true),
            Step::Chrome(script) => execute(views.as_ref().map(|v| &v.chrome), &script, false),
            Step::Snapshot(file) => snapshot(hwnd, views, file),
        };
        match result {
            Ok(rx) => self.pending = Some(Pending::Callback(now + Duration::from_secs(30), rx)),
            Err(e) => self.say(&format!("FAILED: {e}")),
        }
        None
    }
}

fn execute(page: Option<&ICoreWebView2>, script: &str, gesture: bool) -> Result<Receiver<Reply>> {
    let page = page.ok_or("no WebView for JavaScript")?;
    let params = json!({"expression":script, "userGesture":gesture, "awaitPromise":gesture, "returnByValue":true});
    let (tx, rx) = mpsc::channel();
    let handler =
        CallDevToolsProtocolMethodCompletedHandler::create(Box::new(move |status, output| {
            let result = status
                .map_err(|e| e.to_string())
                .and_then(|()| script_result(&output));
            let _ = tx.send(result);
            Ok(())
        }));
    unsafe {
        page.CallDevToolsProtocolMethod(
            w!("Runtime.evaluate"),
            &HSTRING::from(params.to_string()),
            &handler,
        )?
    };
    Ok(rx)
}

fn snapshot(hwnd: HWND, views: Option<Views>, file: String) -> Result<Receiver<Reply>> {
    // The compositor can return black or stale pixels on a locked desktop.
    let drawn = env::var("TUFF_SNAP").as_deref() == Ok("drawn");
    let pixels = if drawn {
        None
    } else {
        draw(hwnd).ok().filter(|p| !p.is_black())
    };
    let (tx, rx) = mpsc::channel();
    if let Some(picture) = pixels {
        thread::spawn(move || {
            let _ = tx.send(picture.save(Path::new(&file)).map_err(|e| e.to_string()));
        });
    } else {
        let views = views.ok_or("no window image or WebViews to draw")?;
        let chrome = capture(&views.chrome)?;
        let mut pages = Vec::new();
        for (page, rect) in views.pages {
            pages.push((
                capture(&page).map_err(|e| e.to_string()),
                [rect.left, rect.top, rect.right, rect.bottom],
            ));
        }
        thread::spawn(move || {
            let compose = || -> Result<String> {
                let deadline = Instant::now() + Duration::from_secs(5);
                let read = |rx: Preview| -> Result<Picture> {
                    let bytes =
                        rx.recv_timeout(deadline.saturating_duration_since(Instant::now()))??;
                    Picture::decode(&bytes)
                };
                let mut picture = read(chrome)?;
                // An unresponsive page should still leave a picture of the
                // browser controls and the other side of a split.
                let mut missing = Vec::new();
                for (page, bounds) in pages {
                    match page.and_then(|rx| read(rx).map_err(|e| e.to_string())) {
                        Ok(page) => picture.overlay(&page, bounds),
                        Err(error) => missing.push(error),
                    }
                }
                let saved = picture.save(Path::new(&file))?;
                if !missing.is_empty() {
                    return Err(
                        format!("{saved} with missing page(s): {}", missing.join(", ")).into(),
                    );
                }
                Ok(saved)
            };
            let _ = tx.send(compose().map_err(|e| e.to_string()));
        });
    }
    Ok(rx)
}

type Preview = Receiver<std::result::Result<Vec<u8>, String>>;

fn capture(view: &ICoreWebView2) -> Result<Preview> {
    let stream = unsafe { SHCreateMemStream(None) }.ok_or("couldn't create an image stream")?;
    let image = stream.clone();
    let (tx, rx) = mpsc::channel();
    let handler = CapturePreviewCompletedHandler::create(Box::new(move |status| {
        let bytes = status
            .map_err(|e| e.to_string())
            .and_then(|()| stream_bytes(&image).map_err(|e| e.to_string()));
        let _ = tx.send(bytes);
        Ok(())
    }));
    unsafe {
        view.CapturePreview(
            COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG,
            &stream,
            &handler,
        )?
    };
    Ok(rx)
}

fn stream_bytes(stream: &IStream) -> Result<Vec<u8>> {
    let mut size = 0;
    let mut count = 0;
    unsafe {
        stream.Seek(0, STREAM_SEEK_END, Some(&mut size))?;
        stream.Seek(0, STREAM_SEEK_SET, None)?;
        let size = u32::try_from(size)?;
        let mut bytes = vec![0; size as usize];
        stream
            .Read(bytes.as_mut_ptr().cast(), size, Some(&mut count))
            .ok()?;
        if count != size {
            return Err("incomplete WebView image".into());
        }
        Ok(bytes)
    }
}

fn draw(hwnd: HWND) -> Result<Picture> {
    let mut rect = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut rect)? };
    let width = rect
        .right
        .checked_sub(rect.left)
        .ok_or("invalid window width")?;
    let height = rect
        .bottom
        .checked_sub(rect.top)
        .ok_or("invalid window height")?;
    if width <= 0 || height <= 0 {
        return Err("empty window".into());
    }
    let length = (width as usize)
        .checked_mul(height as usize)
        .and_then(|n| n.checked_mul(4))
        .filter(|&n| n <= isize::MAX as usize)
        .ok_or("window image too large")?;
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -height, // top-down, matching PNG
            biPlanes: 1,
            biBitCount: 32,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut bits = ptr::null_mut();
    // A 32-bit DIB has no row padding. Copy it only after flushing GDI and
    // deselecting the bitmap, while the owning handle is still alive.
    unsafe {
        let bitmap = Owned::new(CreateDIBSection(
            None,
            &info,
            DIB_RGB_COLORS,
            &mut bits,
            None,
            0,
        )?);
        if bits.is_null() {
            return Err("missing window bitmap".into());
        }
        // PrintWindow can succeed without filling every pixel, for example
        // at the rounded corners of a Windows 11 window.
        ptr::write_bytes(bits.cast::<u8>(), 0, length);
        let dc = CreateCompatibleDC(None);
        if dc.is_invalid() {
            return Err("couldn't create a drawing context".into());
        }
        let old = SelectObject(dc, (*bitmap).into());
        let printed = !old.is_invalid()
            && PrintWindow(hwnd, dc, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT)).as_bool()
            && GdiFlush().as_bool();
        if !old.is_invalid() {
            SelectObject(dc, old);
        }
        let _ = DeleteDC(dc);
        if !printed {
            return Err("couldn't draw the window".into());
        }
        let bytes = std::slice::from_raw_parts(bits.cast::<u8>(), length);
        Ok(Picture::from_window(
            width as usize,
            height as usize,
            bytes.to_vec(),
        ))
    }
}
