use super::{files::*, handles, requests};
use serde_json::{Value, json};
use std::{fs, path::Path};
use url::Url;

fn doc(path: &Path) -> Document {
    let file = LocalFile::parse(Url::from_file_path(path).unwrap().as_str()).unwrap();
    Document::new(file, json!({}), false)
}

#[test]
fn only_local_documents_use_the_message_bridge() {
    for ending in [
        "Md",
        "markdown",
        "mdown",
        "txt",
        "text",
        "log",
        "geojson",
        "JSON",
        "webmanifest",
        "pdf",
        "png",
        "Avif",
        "jfif",
        "gif",
        "jpeg",
        "webp",
        "apng",
        "ico",
    ] {
        assert!(
            handles(&format!(
                "file:///C:/My%20Files/example.{ending}?a=b#page=2"
            )),
            "{ending}"
        );
    }
    for other in [
        "https://site/file.pdf",
        "file://server/share/file.pdf",
        "file:////server/folder/file.md",
        "file:///C:/Windows/NUL.txt",
        "file:///C:/COM1.pdf",
        "file:///C:/foo:bar.txt",
        "file:///C:/test%00.md",
        "file:///C:/image.svg",
        "file:///C:/page.html",
        "file:///C:/doc.json.exe",
        "file:///C:/missing.md/",
        "data:text/plain,file.txt",
    ] {
        assert!(!handles(other), "{other}");
    }
}

#[test]
fn each_file_is_its_own_origin_and_only_its_messages_are_valid() {
    let temp = tempfile::tempdir().unwrap();
    let a = doc(&temp.path().join("a.pdf"));
    let b = doc(&temp.path().join("a.pdf"));
    let msg = json!({"tuff":"viewer","key":a.key,"do":"write"});
    assert_ne!(a.origin, b.origin);
    assert!(a.accepts(&format!("{}#page=3", a.origin), &msg));
    assert!(!b.accepts(&a.origin, &msg));
    assert!(!a.accepts(&b.origin, &msg));
    for suffix in [
        "editor",
        "data",
        "plain",
        "?file=other",
        "index.html",
        "../",
    ] {
        assert!(!a.accepts(&format!("{}{suffix}", a.origin), &msg));
    }
    assert!(!a.accepts(&a.origin, &json!({"tuff":"viewer","key":b.key})));
    assert!(!a.accepts(&a.origin, &json!({"key":a.key})));
}

#[test]
fn text_save_preserves_bom_and_crlf_and_refuses_external_changes() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("notes.md");
    let other = temp.path().join("untouched.txt");
    fs::write(&path, "\u{feff}one\r\ntwo\r\n").unwrap();
    let doc = doc(&path);
    let request = json!({"do":"writeText","text":"café\n🌲\n","path":other});
    assert!(doc.file.write(&request).is_err());
    doc.file.read().unwrap();
    doc.file.write(&request).unwrap();
    assert_eq!(fs::read_to_string(&path).unwrap(), "\u{feff}café\r\n🌲\r\n");
    assert!(!other.exists());
    fs::write(&path, "changes from another app").unwrap();
    assert!(doc.file.write(&request).is_err());
    assert_eq!(
        fs::read_to_string(&path).unwrap(),
        "changes from another app"
    );
}

#[test]
fn wrong_file_and_payload_types_never_replace_the_file() {
    let temp = tempfile::tempdir().unwrap();
    for ext in ["pdf", "json", "png"] {
        let path = temp.path().join(format!("notes.{ext}"));
        fs::write(&path, "original").unwrap();
        let doc = doc(&path);
        doc.file.read().unwrap();
        assert!(
            doc.file
                .write(&json!({"do":"write","data":"YmFk"}))
                .is_err()
        );
        assert!(doc.file.write(&json!({"do":"write","data":"."})).is_err());
        if ext != "json" {
            assert!(
                doc.file
                    .write(&json!({"do":"writeText","text":"new"}))
                    .is_err()
            );
        }
        assert_eq!(fs::read_to_string(&path).unwrap(), "original");
    }
}

#[test]
fn pdf_resources_cannot_escape_the_bundle() {
    let temp = tempfile::tempdir().unwrap();
    let parts = temp.path().join("pdfjs");
    fs::create_dir(&parts).unwrap();
    fs::write(parts.join("pdf.worker.min.mjs"), "worker").unwrap();
    fs::write(temp.path().join("outside.ttf"), "not an asset").unwrap();
    fs::write(parts.join("secret.txt"), "not an asset").unwrap();
    assert_eq!(
        pdf_part(temp.path(), "pdf.worker.min.mjs").unwrap(),
        b"worker"
    );
    for name in [
        "../outside.ttf",
        r"..\outside.ttf",
        "/outside.ttf",
        "secret.txt",
        "NUL.ttf",
        ".ttf",
        "file:other.ttf",
    ] {
        assert!(pdf_part(temp.path(), name).is_err(), "{name}");
    }
}

#[test]
fn source_is_data_even_with_a_script_end_tag() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("example.md");
    let raw = "### title\n</ScRiPt><script>example()</script> &";
    fs::write(&path, raw).unwrap();
    let doc = doc(&path);
    let html = doc
        .html(temp.path(), false, |params| {
            assert_eq!(params["type"], "text/markdown");
            assert_eq!(params["text"], raw);
            Ok(json!({"html":"<meta content=\"script-src 'nonce-good123+='\"><body></body>"}))
        })
        .unwrap();
    assert!(html.contains("<script nonce=\"good123+=\">"));
    assert_eq!(html.to_lowercase().matches("</script>").count(), 1);
    assert!(html.contains("\\u003c/ScRiPt>"));
    assert!(text_editor("<body></body>", "source", "key").is_err());
}

#[test]
fn templates_do_not_expand_braces_in_filenames_or_use_web_file_actions() {
    let temp = tempfile::tempdir().unwrap();
    let doc = doc(&temp.path().join("{{data}}&{{nonce}}.png"));
    let dir = temp.path();
    fs::write(dir.join("viewer.js"), "fetch(location.href, {})").unwrap();
    fs::write(dir.join("viewer.css"), "").unwrap();
    fs::write(dir.join("image.html"),"<title>{{title}}</title><script nonce='{{nonce}}'>{{data}} {{js}} const isWeb = location.protocol.startsWith('http');</script>").unwrap();
    let html = doc.html(dir, false, |_| unreachable!()).unwrap();
    assert!(html.starts_with("<title>{{data}}&amp;{{nonce}}.png</title>"));
    assert!(html.contains("const isWeb = !FILE.path"));
    assert!(html.contains("fetch('/data',"));
    assert!(html.contains(&doc.key));
    assert!(html.contains("\"plus.magnifyingglass\""));
}

#[test]
fn large_screenshots_remain_bounded_and_sharp_at_normal_sizes() {
    let small = requests::clip(1200., 1000., 2.).unwrap();
    assert_eq!(small["scale"], 1.);
    let big = requests::clip(2000., 80000., 3.).unwrap();
    assert_eq!(big["height"], 12000.);
    let ratio = big["scale"].as_f64().unwrap() * 3.;
    assert!(12000. * ratio <= 16000. && 2000. * 12000. * ratio * ratio <= 60_000_001.);
    assert!(requests::clip(0., 1., 2.).is_err());
    assert!(requests::clip(1., f64::NAN, 2.).is_err());
}

#[test]
fn translation_batches_keep_unicode_and_node_ids() {
    let text = "èあ☼".repeat(2000);
    let pairs = json!([[-1, "title"], [7, text], [8, "end"]]);
    let batches = requests::batches(&pairs).unwrap();
    for batch in &batches {
        assert!(batch.iter().map(|(_, s)| s.len()).sum::<usize>() <= 4500);
    }
    let all = batches
        .iter()
        .flatten()
        .filter_map(|(id, s)| (*id == 7).then_some(*s))
        .collect::<String>();
    assert_eq!(all, text);
    assert_eq!(requests::language("zh_tw").as_deref(), Some("zh-TW"));
    assert_eq!(requests::language("pt-BR").as_deref(), Some("pt"));
    assert!(requests::language("en&extra").is_none());
    assert!(requests::batches(&Value::Null).is_err());
}

#[test]
fn windows_unicode_text_reopens_with_the_same_byte_order() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("note.txt");
    for little in [true, false] {
        let bytes = |s: &str| {
            std::iter::once(0xfeff)
                .chain(s.encode_utf16())
                .flat_map(|v| {
                    if little {
                        v.to_le_bytes()
                    } else {
                        v.to_be_bytes()
                    }
                })
                .collect::<Vec<_>>()
        };
        fs::write(&path, bytes("hi 🌲\r\n")).unwrap();
        let doc = doc(&path);
        doc.html(temp.path(), false, |p| {
            assert_eq!(p["text"], "hi 🌲\r\n");
            Ok(json!({"html":"<meta content=\"script-src 'nonce-good123+='\"><body></body>"}))
        })
        .unwrap();
        let edits = "salut 川\n";
        let expected = bytes("salut 川\r\n");
        assert_eq!(doc.file.text_copy(edits).unwrap(), expected);
        doc.file
            .write(&json!({"do":"writeText","text":edits}))
            .unwrap();
        assert_eq!(fs::read(&path).unwrap(), expected);
    }
}

#[test]
fn element_picker_only_saves_single_selectors() {
    assert!(requests::valid_selector(
        "#chapter > div.card:nth-of-type(3)"
    ));
    for s in [
        "",
        "p, article",
        "#menu { color: blue }",
        "@import",
        "/*hide*/p",
        "x\nbody",
    ] {
        assert!(!requests::valid_selector(s));
    }
}

#[test]
fn toolbar_settings_only_accept_known_choices() {
    let temp = tempfile::tempdir().unwrap();
    remember(
        temp.path(),
        &json!({"key":"secret", "color":"green","grid":true,"info":23}),
    )
    .unwrap();
    remember(temp.path(), &json!({"color":"unavailable","sidebar":false})).unwrap();
    let saved = preferences(temp.path());
    assert_eq!(saved, json!({"color":"green","sidebar":false,"grid":true}));
    let mut target = Value::Null;
    apply_preferences(&mut target, &saved);
    assert_eq!(target["viewers"]["markupColor"], "green");
}
