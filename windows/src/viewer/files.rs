use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Mutex,
};
use url::Url;
use uuid::Uuid;

pub(super) type Result<T> = std::result::Result<T, String>;
pub(super) const MAX_BINARY: usize = 150_000_000;
const MAX_TEXT: usize = 10 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Kind {
    Text,
    Image,
    Pdf,
}

#[derive(Debug)]
pub(super) struct LocalFile {
    pub path: PathBuf,
    pub url: Url,
    pub kind: Kind,
    mime: &'static str,
    // A reload starts a new revision. Never silently overwrite another editor's work.
    revision: Mutex<Option<Revision>>,
}

#[derive(Debug)]
struct Revision {
    digest: [u8; 32],
    encoding: Encoding,
    crlf: bool,
}

#[derive(Debug, Clone, Copy)]
enum Encoding {
    Utf8,
    Utf8Bom,
    Utf16Le,
    Utf16Be,
}

impl Encoding {
    fn of(bytes: &[u8]) -> Self {
        match bytes {
            [0xef, 0xbb, 0xbf, ..] => Self::Utf8Bom,
            [0xff, 0xfe, ..] => Self::Utf16Le,
            [0xfe, 0xff, ..] => Self::Utf16Be,
            _ => Self::Utf8,
        }
    }

    fn text(self, bytes: &[u8]) -> Result<std::borrow::Cow<'_, str>> {
        let invalid = "This file isn’t valid UTF-8 or UTF-16 text";
        match self {
            Self::Utf8 | Self::Utf8Bom => {
                std::str::from_utf8(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes))
                    .map(Into::into)
                    .map_err(|_| invalid.to_owned())
            }
            Self::Utf16Le | Self::Utf16Be => {
                let (pairs, remainder) = bytes[2..].as_chunks::<2>();
                if !remainder.is_empty() {
                    return Err(invalid.into());
                }
                let units = pairs.iter().map(|&pair| {
                    if matches!(self, Self::Utf16Le) {
                        u16::from_le_bytes(pair)
                    } else {
                        u16::from_be_bytes(pair)
                    }
                });
                char::decode_utf16(units)
                    .collect::<std::result::Result<String, _>>()
                    .map(Into::into)
                    .map_err(|_| invalid.to_owned())
            }
        }
    }
}

impl Revision {
    fn new(bytes: &[u8], text: bool) -> Self {
        let encoding = Encoding::of(bytes);
        let crlf = text
            && match encoding {
                Encoding::Utf8 | Encoding::Utf8Bom => bytes
                    .split(|&b| b == b'\n')
                    .next()
                    .is_some_and(|v| v.ends_with(b"\r")),
                Encoding::Utf16Le => bytes.windows(4).any(|v| v == b"\r\0\n\0"),
                Encoding::Utf16Be => bytes.windows(4).any(|v| v == b"\0\r\0\n"),
            };
        Self {
            digest: Sha256::digest(bytes).into(),
            encoding,
            crlf,
        }
    }

    fn encoded(&self, text: &str) -> Vec<u8> {
        let normalized;
        let text = if self.crlf {
            normalized = text.replace("\r\n", "\n").replace('\n', "\r\n");
            &normalized
        } else {
            text
        };
        match self.encoding {
            Encoding::Utf8 => text.as_bytes().to_vec(),
            Encoding::Utf8Bom => [b"\xef\xbb\xbf".as_slice(), text.as_bytes()].concat(),
            Encoding::Utf16Le => std::iter::once(0xfeff)
                .chain(text.encode_utf16())
                .flat_map(u16::to_le_bytes)
                .collect(),
            Encoding::Utf16Be => std::iter::once(0xfeff)
                .chain(text.encode_utf16())
                .flat_map(u16::to_be_bytes)
                .collect(),
        }
    }
}

impl LocalFile {
    pub fn parse(s: &str) -> Result<Self> {
        // URL normalization collapses extra leading slashes before the
        // parsed path is available. Reject UNC syntax first.
        if s.get(5..)
            .is_some_and(|tail| tail.starts_with("////") || tail.starts_with(r"\\"))
        {
            return Err("Choose a local file".into());
        }
        let url = Url::parse(s).map_err(error)?;
        if url.scheme() != "file"
            || url.host_str().is_some()
            || url.path().starts_with("//")
            || url.path().ends_with('/')
        {
            return Err("Choose a local file".into());
        }
        let path = url.to_file_path().map_err(|_| "Invalid file address")?;
        let decoded = path.to_string_lossy();
        let rest = decoded.trim_start_matches('/');
        let rest =
            if rest.as_bytes().get(1) == Some(&b':') && rest.as_bytes()[0].is_ascii_alphabetic() {
                &rest[2..]
            } else {
                rest
            };
        if !path.is_absolute()
            || decoded.starts_with(r"\\")
            || decoded.contains('\0')
            || rest.contains(':')
            || rest
                .split(['/', '\\'])
                .any(|s| s == ".." || s.ends_with([' ', '.']) || device(s))
        {
            return Err("Invalid local path".into());
        }
        let ext = path
            .extension()
            .and_then(|v| v.to_str())
            .unwrap_or_default()
            .to_ascii_lowercase();
        let mime = match ext.as_str() {
            "md" | "mdown" | "markdown" | "mkd" | "mkdn" | "mdwn" => "text/markdown",
            "json" | "geojson" | "webmanifest" => "application/json",
            "txt" | "text" | "log" => "text/plain",
            "pdf" => "application/pdf",
            "png" | "apng" => "image/png",
            "jpg" | "jpeg" | "jpe" | "jfif" => "image/jpeg",
            "gif" => "image/gif",
            "webp" => "image/webp",
            "avif" => "image/avif",
            "bmp" => "image/bmp",
            "ico" => "image/x-icon",
            _ => return Err("Unsupported file type".into()),
        };
        let kind = if mime == "application/pdf" {
            Kind::Pdf
        } else if mime.starts_with("image/") {
            Kind::Image
        } else {
            Kind::Text
        };
        Ok(Self {
            path,
            url,
            kind,
            mime,
            revision: Mutex::new(None),
        })
    }

    pub fn name(&self) -> &str {
        self.path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("File")
    }

    fn limit(&self) -> usize {
        match self.mime {
            "application/json" => 3 * 1024 * 1024,
            _ if self.kind == Kind::Text => MAX_TEXT,
            _ => MAX_BINARY,
        }
    }

    pub fn read(&self) -> Result<Vec<u8>> {
        let mut revision = self.revision.lock().map_err(error)?;
        let bytes = read_limited(&self.path, self.limit())?;
        *revision = Some(Revision::new(&bytes, self.kind == Kind::Text));
        Ok(bytes)
    }

    pub fn text_copy(&self, text: &str) -> Result<Vec<u8>> {
        self.revision
            .lock()
            .map_err(error)?
            .as_ref()
            .map(|original| original.encoded(text))
            .ok_or_else(|| "This file hasn’t finished opening".to_owned())
    }

    pub fn write(&self, message: &Value) -> Result<()> {
        let mut revision = self.revision.lock().map_err(error)?;
        let original = revision
            .as_ref()
            .ok_or("The file hasn't finished opening")?;
        let data = match (self.kind, message["do"].as_str()) {
            (Kind::Pdf, Some("write")) => {
                let bytes = decode(&message["data"])?;
                if !bytes.starts_with(b"%PDF-") {
                    return Err("Invalid PDF".into());
                }
                bytes
            }
            (Kind::Text, Some("writeText")) => {
                let text = message["text"].as_str().ok_or("Missing text")?;
                original.encoded(text)
            }
            _ => return Err("This viewer cannot change that file".into()),
        };
        if data.len() > self.limit() {
            return Err("The edited file is too large to reopen".into());
        }
        if fs::symlink_metadata(&self.path)
            .map_err(error)?
            .is_symlink()
            || original.digest
                != <[u8; 32]>::from(Sha256::digest(read_limited(&self.path, self.limit())?))
        {
            return Err("The file changed on disk. Save a copy to keep your edits.".into());
        }
        save(&self.path, &data)?;
        *revision = Some(Revision::new(&data, self.kind == Kind::Text));
        Ok(())
    }
}

// Win32 also treats these names as devices with an extension.
fn device(s: &str) -> bool {
    let stem = s
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || (stem.starts_with("COM") || stem.starts_with("LPT"))
        && stem[3..].chars().count() == 1
        && stem.ends_with(['1', '2', '3', '4', '5', '6', '7', '8', '9', '¹', '²', '³'])
}

pub(super) fn read_limited(path: &Path, max: usize) -> Result<Vec<u8>> {
    let file = File::open(path).map_err(error)?;
    let meta = file.metadata().map_err(error)?;
    if !meta.is_file() || meta.len() > max as u64 {
        return Err("This file is too large for the viewer".into());
    }
    let mut bytes = Vec::with_capacity(meta.len() as usize);
    file.take(max as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(error)?;
    if bytes.len() > max {
        return Err("This file is too large for the viewer".into());
    }
    Ok(bytes)
}

pub(super) fn save(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut temp =
        tempfile::NamedTempFile::new_in(path.parent().ok_or("Missing folder")?).map_err(error)?;
    temp.write_all(bytes).map_err(error)?;
    temp.as_file().sync_all().map_err(error)?;
    #[cfg(windows)]
    if path.exists() {
        // Preserve the owner's ACLs and alternate streams when replacing a file.
        use windows::{
            Win32::Storage::FileSystem::{FILE_ATTRIBUTE_NORMAL, ReplaceFileW, SetFileAttributesW},
            core::{HSTRING, PCWSTR},
        };
        let temp = temp.into_temp_path();
        return unsafe {
            SetFileAttributesW(&HSTRING::from(temp.as_os_str()), FILE_ATTRIBUTE_NORMAL)
                .map_err(error)?;
            ReplaceFileW(
                &HSTRING::from(path.as_os_str()),
                &HSTRING::from(temp.as_os_str()),
                PCWSTR::null(),
                Default::default(),
                None,
                None,
            )
        }
        .map_err(error);
    }
    temp.persist(path).map_err(error)?;
    Ok(())
}

pub(super) fn decode(value: &Value) -> Result<Vec<u8>> {
    let data = value.as_str().ok_or("No data to save")?;
    if data.len() > MAX_BINARY.div_ceil(3) * 4 {
        return Err("The file is too large".into());
    }
    STANDARD.decode(data).map_err(error)
}

pub(super) fn error(e: impl std::fmt::Display) -> String {
    e.to_string()
}

pub(super) fn pages() -> Result<PathBuf> {
    Ok(std::env::current_exe()
        .map_err(error)?
        .with_file_name("Pages"))
}

fn escaped(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

pub(super) fn failed(reason: &str) -> String {
    format!(
        "<!doctype html><meta charset=utf-8><meta name=color-scheme content='light dark'><style>body{{margin:10%;font:16px system-ui}}</style><h2>Couldn’t open this file</h2><p>{}</p>",
        escaped(reason)
    )
}

pub(super) fn pdf_part(folder: &Path, name: &str) -> Result<Vec<u8>> {
    if name.is_empty()
        || name.starts_with('.')
        || device(name)
        || !name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"._-".contains(&c))
        || !(matches!(name, "pdf.worker.min.mjs" | "pdf-lib.min.js")
            || [".bcmap", ".ttf", ".pfb", ".wasm"]
                .iter()
                .any(|ext| name.ends_with(ext)))
    {
        return Err("Unknown PDF resource".into());
    }
    read_limited(&folder.join("pdfjs").join(name), 16 * 1024 * 1024)
}

pub(super) struct Document {
    pub file: LocalFile,
    pub origin: String,
    pub key: String,
    pub private: bool,
    pub settings: Value,
}

impl Document {
    pub fn new(file: LocalFile, settings: Value, private: bool) -> Self {
        Self {
            file,
            settings,
            private,
            origin: format!("https://{}.tuff.invalid/", Uuid::new_v4().simple()),
            key: Uuid::new_v4().simple().to_string(),
        }
    }

    pub fn route<'a>(&self, address: &'a str) -> Option<&'a str> {
        let route = address.split('#').next()?.strip_prefix(&self.origin)?;
        match route {
            "" => Some(route),
            "editor" if self.file.kind == Kind::Image => Some(route),
            "plain" if self.file.kind == Kind::Pdf => Some(route),
            _ => None,
        }
    }

    pub fn accepts(&self, source: &str, msg: &Value) -> bool {
        matches!(self.route(source), Some("" | "editor"))
            && msg["tuff"] == "viewer"
            && msg["key"].as_str() == Some(&self.key)
    }

    pub fn html(
        &self,
        folder: &Path,
        editor: bool,
        render: impl FnOnce(Value) -> Result<Value>,
    ) -> Result<String> {
        let accent = self.settings["theme"]["tintHex"]
            .as_str()
            .filter(|v| {
                v.len() == 7 && v.starts_with('#') && v[1..].bytes().all(|c| c.is_ascii_hexdigit())
            })
            .unwrap_or("#475b93");
        if self.file.kind == Kind::Text {
            let bytes = self.file.read()?;
            let text = Encoding::of(&bytes).text(&bytes)?;
            let made = render(
                json!({"url":self.file.url.as_str(), "type":self.file.mime, "text":text, "accent":accent}),
            )?;
            let html = made["html"]
                .as_str()
                .ok_or("This document cannot be rendered")?;
            return text_editor(html, &text, &self.key);
        }
        let pdf = self.file.kind == Kind::Pdf;
        let read =
            |name: &str| fs::read_to_string(folder.join(name)).map_err(|e| format!("{name} — {e}"));
        let mut html = read(if editor {
            "editor.html"
        } else if pdf {
            "pdf.html"
        } else {
            "image.html"
        })?;
        let mut js = read("viewer.js")?.replace("fetch(location.href,", "fetch('/data',");
        js.push_str(include_str!("bridge.js"));
        let prefs = &self.settings["viewers"];
        let kept = json!({"info":prefs["imageInfo"],"grid":prefs["transparencyGrid"],"sidebar":prefs["pdfSidebar"],
            "style":prefs["markupStyle"].as_str().unwrap_or("Highlight"), "color":prefs["markupColor"].as_str().unwrap_or("yellow")});
        let file = json!({"key":self.key, "path":self.file.path, "url":self.file.url.as_str(), "type":self.file.mime, "name":self.file.name(), "private":self.private});
        // Microsoft Fluent System Icons (MIT), selected from the original Windows viewer.
        let data = format!(
            "const ICONS = {}, FILE = {file}, KEPT = {kept};",
            include_str!("icons.json")
        )
        .replace('<', "\\u003c");
        let css = format!(
            ":root{{--tint:{accent};}}\n{}\n{}",
            include_str!("palette.css"),
            read("viewer.css")?
        );
        if pdf {
            html = html
                .replace("{{pdfjs}}", &read("pdfjs/pdf.min.mjs")?)
                .replace("{{pdfviewer}}", &read("pdfjs/pdf_viewer.mjs")?)
                .replace("{{pdfcss}}", &read("pdfjs/pdf_viewer.css")?)
                .replace(
                    "if (FILE.data) { original = fromBase64(FILE.data); FILE.data = null; }",
                    "original = await fileBytes();",
                )
                .replace(
                    "new URL(location.href); url.hash",
                    "new URL(FILE.url); url.hash",
                )
                .replace("await request('ask', prompt)", "await viewerPrompt(prompt)");
        } else if editor {
            html = html
                .replace("{{back}}", "var(--chrome)")
                .replace("Save to Downloads", "Save As…");
        } else {
            html = html.replace("location.protocol.startsWith('http')", "!FILE.path");
        }
        // Substitute untrusted values last. A filename can itself contain template tokens.
        let html = html
            .replace("{{css}}", &css)
            .replace("{{js}}", &js)
            .replace("{{nonce}}", &Uuid::new_v4().simple().to_string());
        let (head, tail) = html
            .split_once("{{data}}")
            .ok_or("The viewer template is missing its data slot")?;
        Ok(format!(
            "{}{data}{tail}",
            head.replace("{{title}}", &escaped(self.file.name()))
        ))
    }
}

pub(super) fn text_editor(html: &str, text: &str, key: &str) -> Result<String> {
    let nonce = html
        .split_once("script-src 'nonce-")
        .and_then(|(_, rest)| rest.split_once('\''))
        .map(|(n, _)| n)
        .filter(|n| {
            !n.is_empty()
                && n.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"+/=-_".contains(&b))
        })
        .ok_or("Missing viewer policy")?;
    let (page, end) = html.rsplit_once("</body>").ok_or("Missing viewer body")?;
    let payload = json!({"text":text, "key":key})
        .to_string()
        .replace('<', "\\u003c");
    Ok(format!(
        "{page}<script nonce=\"{nonce}\">({})({payload})</script></body>{end}",
        include_str!("edit.js")
    ))
}

// Viewer toolbar choices, kept separately so a background tab never has to
// rewrite the app's settings. Only these five fields can come from a viewer.
const CHOICES: [(&str, &str); 5] = [
    ("info", "imageInfo"),
    ("grid", "transparencyGrid"),
    ("sidebar", "pdfSidebar"),
    ("style", "markupStyle"),
    ("color", "markupColor"),
];

pub(super) fn apply_preferences(settings: &mut Value, prefs: &Value) {
    for (name, field) in CHOICES {
        let v = &prefs[name];
        let valid = match name {
            "style" => matches!(v.as_str(), Some("Highlight" | "Underline" | "StrikeOut")),
            "color" => matches!(
                v.as_str(),
                Some("yellow" | "green" | "blue" | "pink" | "purple")
            ),
            _ => v.is_boolean(),
        };
        if valid {
            settings["viewers"][field] = v.clone();
        }
    }
}

pub(super) fn preferences(data: &Path) -> Value {
    read_limited(&data.join("viewer-preferences.json"), 4096)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({}))
}

pub(super) fn remember(data: &Path, msg: &Value) -> Result<()> {
    let mut prefs = preferences(data);
    let mut checked = json!({});
    apply_preferences(&mut checked, msg);
    for (name, field) in CHOICES {
        if let Some(value) = checked["viewers"].get(field) {
            prefs[name] = value.clone();
        }
    }
    save(
        &data.join("viewer-preferences.json"),
        prefs.to_string().as_bytes(),
    )
}
