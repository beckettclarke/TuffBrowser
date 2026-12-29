use super::{array, text};
use serde_json::{Value, json};
use uuid::Uuid;

/// The tint's hue, with enough contrast for links on the page.
fn accent(settings: &Value) -> String {
    let hex = text(&settings["theme"]["tintHex"]).trim_start_matches('#');
    let rgb = if hex.len() == 6 {
        u32::from_str_radix(hex, 16).ok()
    } else {
        None
    }
    .unwrap_or(0x0e1a1c);
    let [r, g, b] = [16, 8, 0].map(|shift| ((rgb >> shift) & 255u32) as f64 / 255.);
    let (max, min) = (r.max(g).max(b), r.min(g).min(b));
    let d = max - min;
    let s = if d == 0. {
        0.
    } else {
        d / (1. - (max + min - 1.).abs())
    };
    let (hue, saturation) = if s < 0.08 {
        (245., 0.5)
    } else {
        let h = if max == r {
            (g - b) / d
        } else if max == g {
            (b - r) / d + 2.
        } else {
            (r - g) / d + 4.
        };
        (60. * h, s)
    };
    let light = if 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.55 {
        62
    } else {
        42
    };
    format!(
        "hsl({hue:.1} {:.1}% {light}%)",
        (saturation * 90.).clamp(35., 70.)
    )
}

fn bookmarks(settings: &Value) -> String {
    let commands = crate::settings::commands(settings);
    let shortcut = array(&commands)
        .iter()
        .find(|item| item["id"] == "bookmark")
        .and_then(|item| item["keys"].as_str())
        .unwrap_or_default();
    // Never insert settings text directly into a script, including a closing tag.
    let keys = json!({"bookmark":shortcut})
        .to_string()
        .replace('<', "\\u003c");
    include_str!("../../Tuff.App/Pages/bookmarks.html")
        .replace("<script>", concat!(include_str!("bookmark-editor.html"), "\n<script>"))
        // NavigateToString has an opaque origin. Keep expansion in the page's Set.
        .replace("new Set(JSON.parse(sessionStorage.getItem('expanded') || '[]'))", "new Set()")
        .replace("sessionStorage.setItem('expanded', JSON.stringify([...expanded]));", "")
        .replace("let toastTimer;", concat!(include_str!("bookmark-editor.js"), "\n  let toastTimer;"))
        .replace("send('bm.edit', { id: b.id }, 0)", "editBookmark(b)")
        .replace("send('bm.delete', { id: b.id }, 0)",
                 "send('bm.delete', { id: b.id, title: b.title, count: b.folder ? pagesIn(b.children) : 0 }, 0)")
        .replace("await send('bm.undo', {}, 0); } catch {}",
                 "await send('bm.undo', {}, 0); } catch (e) { toast(e.message, true); }")
        .replace("send('bm.newFolder', { folder: place && place !== RECENT ? place : null }, 0).then(refresh)",
                 "editBookmark(null, place === RECENT ? null : place)")
        .replace("__KEYS__", &keys)
}

fn downloads() -> String {
    include_str!("../../Tuff.App/Pages/downloads.html")
        .replace("Show in Finder", "Show in Folder")
        .replace("Move File to Trash", "Move File to Recycle Bin")
        .replace(
            "Remove and Trash Files",
            "Remove and Move Files to Recycle Bin",
        )
        .replace("Apps & Disk Images", "Apps & Installers")
        .replace(
            "toast('Use Open Torrent File… to pick torrent files from Finder')",
            "window.tuffDropped([...e.dataTransfer.files])",
        )
        .replace("from Finder", "from File Explorer")
        .replace(
            "Like en0 or utun3; empty for any.",
            "For example, Ethernet or Wi-Fi. Leave blank for any.",
        )
        .replace("'WebKit downloads", "'The browser downloads")
        .replace("⌘↩", "Ctrl+Enter")
        .replace("'↩'", "'Enter'")
}

/// Only compiled-in assets are trusted. Give each document its own script nonce,
/// so arbitrary inline scripts and event attributes remain blocked.
pub fn html(name: &str, settings: &Value) -> Option<String> {
    let source = match name {
        "bookmarks" => bookmarks(settings),
        "history" => include_str!("../../Tuff.App/Pages/history.html").to_owned(),
        "downloads" => downloads(),
        _ => return None,
    };
    let nonce = Uuid::new_v4().simple();
    let policy = format!(
        r#"<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-{nonce}'; img-src data: tuff:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">"#
    );
    let bridge = format!("<script nonce=\"{nonce}\">\n{}", include_str!("bridge.js"));
    Some(
        source
            .replace("<meta charset=\"utf-8\">", &policy)
            .replace("-apple-system", "'Segoe UI Variable Text', 'Segoe UI'")
            .replace("ui-rounded, ", "'Segoe UI Variable Display', ")
            .replace("ui-monospace, Menlo, ", "'Cascadia Mono', Consolas, ")
            .replace("e.metaKey", "e.ctrlKey")
            .replace("__ACCENT__", &accent(settings))
            .replace("<script>", &bridge),
    )
}
