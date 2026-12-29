//! Disk, Windows image codecs, OCR and user-protected signatures. Keep WebView2
//! objects on the owning STA even while work runs on a background thread.
use super::files::{self, Result, error};
use serde_json::{Value, json};
use std::{cell::RefCell, collections::HashMap, path::Path, sync::mpsc, thread};
use windows::{
    ApplicationModel::DataTransfer::{Clipboard, DataPackage},
    Graphics::Imaging::{
        BitmapAlphaMode, BitmapDecoder, BitmapEncoder, BitmapPixelFormat, BitmapTransform,
        ColorManagementMode, ExifOrientationMode,
    },
    Media::Ocr::OcrEngine,
    Security::Cryptography::{CryptographicBuffer, DataProtection::DataProtectionProvider},
    Storage::Streams::{
        InMemoryRandomAccessStream, InputStreamOptions, RandomAccessStreamReference,
    },
    Win32::{
        Foundation::HWND,
        System::Com::{
            COINIT, COINIT_APARTMENTTHREADED, COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize,
        },
        UI::{
            Shell::{OAIF_EXEC, OPENASINFO, SHOpenWithDialog},
            WindowsAndMessaging::{KillTimer, SetTimer},
        },
    },
    core::{HSTRING, PCWSTR, Result as WinResult},
};

type Pending = Box<dyn FnMut() -> bool>;
thread_local! {
    static WORK: RefCell<HashMap<usize, Pending>> = RefCell::new(HashMap::new());
}

// No nested message loop while a WebView2 event handler is on the stack.
unsafe extern "system" fn poll(_: HWND, _: u32, id: usize, _: u32) {
    let Some(mut ready) = WORK.with_borrow_mut(|work| work.remove(&id)) else {
        return;
    };
    if ready() {
        unsafe {
            let _ = KillTimer(None, id);
        }
    } else {
        WORK.with_borrow_mut(|work| work.insert(id, ready));
    }
}

pub fn background<T: Send + 'static>(
    job: impl FnOnce() -> Result<T> + Send + 'static,
    done: impl FnOnce(Result<T>) + 'static,
) {
    let id = unsafe { SetTimer(None, 0, 25, Some(poll)) };
    if id == 0 {
        return done(Err("Couldn’t start the viewer task".into()));
    }
    let (tx, rx) = mpsc::channel();
    let _ = thread::Builder::new().spawn(move || {
        let _ = tx.send(job());
    });
    let mut done = Some(done);
    WORK.with_borrow_mut(|work| {
        work.insert(
            id,
            Box::new(move || {
                let value = match rx.try_recv() {
                    Ok(value) => value,
                    Err(mpsc::TryRecvError::Empty) => return false,
                    Err(_) => Err("The viewer task stopped".into()),
                };
                if let Some(done) = done.take() {
                    done(value);
                }
                true
            }),
        )
    });
}

// rfd initializes an STA for file pickers. The WinRT decoders, in
// contrast, block on async operations and need an MTA. Scope each apartment
// to only that work, so a conversion can be followed by a Save As dialog.
struct Apartment;

impl Apartment {
    fn enter(kind: COINIT) -> WinResult<Self> {
        unsafe {
            CoInitializeEx(None, kind).ok()?;
        }
        Ok(Self)
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe {
            CoUninitialize();
        }
    }
}

pub fn save_as(name: &str, bytes: &[u8]) -> Result<bool> {
    let name = name.rsplit(['/', '\\', ':']).next().unwrap_or("File");
    let Some(path) = rfd::FileDialog::new().set_file_name(name).save_file() else {
        return Ok(false);
    };
    files::save(&path, bytes)?;
    Ok(true)
}

pub fn open_with(path: &Path) -> WinResult<()> {
    let _apartment = Apartment::enter(COINIT_APARTMENTTHREADED)?;
    let name = HSTRING::from(path.as_os_str());
    let info = OPENASINFO {
        pcszFile: PCWSTR(name.as_ptr()),
        oaifInFlags: OAIF_EXEC,
        ..Default::default()
    };
    unsafe { SHOpenWithDialog(None, &info) }
}

fn stream(bytes: &[u8]) -> WinResult<InMemoryRandomAccessStream> {
    let stream = InMemoryRandomAccessStream::new()?;
    stream
        .WriteAsync(&CryptographicBuffer::CreateFromByteArray(bytes)?)?
        .join()?;
    stream.Seek(0)?;
    Ok(stream)
}

fn bytes(buffer: &windows::Storage::Streams::IBuffer) -> WinResult<Vec<u8>> {
    let mut data = windows::core::Array::new();
    CryptographicBuffer::CopyToByteArray(buffer, &mut data)?;
    Ok(data.to_vec())
}

pub fn copy_image(png: &[u8]) -> WinResult<()> {
    let _apartment = Apartment::enter(COINIT_MULTITHREADED)?;
    let package = DataPackage::new()?;
    package.SetBitmap(&RandomAccessStreamReference::CreateFromStream(&stream(
        png,
    )?)?)?;
    Clipboard::SetContent(&package)?;
    Clipboard::Flush()
}

pub fn copy_text(text: &str) -> WinResult<()> {
    let package = DataPackage::new()?;
    package.SetText(&HSTRING::from(text))?;
    Clipboard::SetContent(&package)?;
    Clipboard::Flush()
}

pub fn gif(png: &[u8]) -> WinResult<Vec<u8>> {
    let _apartment = Apartment::enter(COINIT_MULTITHREADED)?;
    let from = stream(png)?;
    let decoder = BitmapDecoder::CreateAsync(&from)?.join()?;
    let bitmap = decoder
        .GetSoftwareBitmapConvertedAsync(BitmapPixelFormat::Bgra8, BitmapAlphaMode::Premultiplied)?
        .join()?;
    let to = InMemoryRandomAccessStream::new()?;
    let encoder = BitmapEncoder::CreateAsync(BitmapEncoder::GifEncoderId()?, &to)?.join()?;
    encoder.SetSoftwareBitmap(&bitmap)?;
    encoder.FlushAsync()?.join()?;
    to.Seek(0)?;
    let size = to.Size()? as u32;
    let buffer = windows::Storage::Streams::Buffer::Create(size)?;
    bytes(
        &to.ReadAsync(&buffer, size, InputStreamOptions::None)?
            .join()?,
    )
}

pub fn ocr(png: &[u8]) -> WinResult<Value> {
    let _apartment = Apartment::enter(COINIT_MULTITHREADED)?;
    let engine = OcrEngine::TryCreateFromUserProfileLanguages().or_else(|_| {
        OcrEngine::TryCreateFromLanguage(&OcrEngine::AvailableRecognizerLanguages()?.GetAt(0)?)
    })?;
    let from = stream(png)?;
    let decoder = BitmapDecoder::CreateAsync(&from)?.join()?;
    let (w, h) = (decoder.PixelWidth()? as f64, decoder.PixelHeight()? as f64);
    let scale = (OcrEngine::MaxImageDimension()? as f64 / w.max(h)).min(1.0);
    let width = ((w * scale) as u32).max(1);
    let transform = BitmapTransform::new()?;
    transform.SetScaledWidth(width)?;
    transform.SetScaledHeight(((h * scale) as u32).max(1))?;
    let bitmap = decoder
        .GetSoftwareBitmapTransformedAsync(
            BitmapPixelFormat::Bgra8,
            BitmapAlphaMode::Premultiplied,
            &transform,
            ExifOrientationMode::IgnoreExifOrientation,
            ColorManagementMode::DoNotColorManage,
        )?
        .join()?;
    let found = engine.RecognizeAsync(&bitmap)?.join()?;
    let mut lines = Vec::new();
    // The viewer positions both axes as fractions of the displayed width.
    let d = width as f32;
    for line in found.Lines()? {
        let mut words = Vec::new();
        for word in line.Words()? {
            let r = word.BoundingRect()?;
            words.push(json!([
                word.Text()?.to_string(),
                r.X / d,
                r.Y / d,
                r.Width / d,
                r.Height / d
            ]));
        }
        lines.push(Value::Array(words));
    }
    Ok(Value::Array(lines))
}

fn protect(data: &[u8], writing: bool) -> WinResult<Vec<u8>> {
    let _apartment = Apartment::enter(COINIT_MULTITHREADED)?;
    let input = CryptographicBuffer::CreateFromByteArray(data)?;
    let answer = if writing {
        DataProtectionProvider::CreateOverloadExplicit(&HSTRING::from("LOCAL=user"))?
            .ProtectAsync(&input)?
    } else {
        DataProtectionProvider::new()?.UnprotectAsync(&input)?
    };
    bytes(&answer.join()?)
}

pub fn signature(path: &Path) -> Result<Option<Vec<u8>>> {
    if !path.exists() {
        return Ok(None);
    }
    let sealed = files::read_limited(path, 8 * 1024 * 1024)?;
    protect(&sealed, false).map(Some).map_err(error)
}

pub fn keep_signature(path: &Path, png: Option<&[u8]>) -> Result<()> {
    if let Some(data) = png {
        if data.len() > 4 * 1024 * 1024 || !data.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err("Invalid signature".into());
        }
        std::fs::create_dir_all(path.parent().ok_or("Missing data folder")?).map_err(error)?;
        files::save(path, &protect(data, true).map_err(error)?)?;
    } else if path.exists() {
        std::fs::remove_file(path).map_err(error)?;
    }
    Ok(())
}
