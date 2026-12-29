use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::io::Cursor;
use tempfile::tempdir;

const HERE: &str = "11111111-1111-1111-1111-111111111111";
const THERE: &str = "22222222-2222-2222-2222-222222222222";
const THIRD: &str = "33333333-3333-3333-3333-333333333333";

fn core(method: &str, p: Value) -> std::result::Result<Value, String> {
    match method {
        "backup.prepare" => Ok(
            json!({"bookmarks":1,"history":2,"passwords":0,"passwordsKey":STANDARD.encode([23;32])}),
        ),
        "backup.check" => {
            assert!(
                Path::new(p["folder"].as_str().unwrap())
                    .join("passwords.key")
                    .exists()
            );
            Ok(json!(true))
        }
        "backup.move" => Ok(json!(true)),
        _ => panic!("unexpected call: {method}"),
    }
}

fn snapshot(id: &str) -> Value {
    json!({"profiles":[{"id":id,"name":"Personal"}],"spaces":[{"name":"Home","profile":id,"tabs":[{"title":"Tuff","url":"https://example.org"}]}]})
}

fn put(data: &Path, name: &str, bytes: impl AsRef<[u8]>) {
    let file = data.join(name);
    fs::create_dir_all(file.parent().unwrap()).unwrap();
    fs::write(file, bytes).unwrap();
}

fn stored(data: &Path, name: &str) -> String {
    fs::read_to_string(data.join(name)).unwrap()
}

#[test]
fn protected_files_match_the_existing_envelope() {
    // Independent fixture with salt 00…0f, nonce 10…1b, UTF-8 password.
    let fixture = STANDARD.decode("VFVGRkJLVVABAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaG4ZihMfAWdnNGuvM5d9VrmzYyxmXutkXid7C0PZdWE0=").unwrap();
    let mut bytes = fixture.clone();
    let start = archive::decrypt(&mut bytes, "hünter2").unwrap();
    assert_eq!(&bytes[start..bytes.len() - 16], b"PK test payload");
    assert_eq!(
        archive::decrypt(&mut fixture.clone(), "hunter2")
            .unwrap_err()
            .to_string(),
        "That password is wrong."
    );
    assert!(archive::decrypt(&mut bytes[..20], "x").is_err());
    let mut payload = b"PK other".to_vec();
    let mut sealed = archive::seal(&mut payload, "test").unwrap().to_vec();
    sealed.extend(payload);
    let at = archive::decrypt(&mut sealed, "test").unwrap();
    assert_eq!(&sealed[at..sealed.len() - 16], b"PK other");
}

#[test]
fn reject_unsafe_zip_entries_in_backups_and_exports() {
    use zip::{ZipWriter, write::SimpleFileOptions};
    for path in [
        "../out",
        "a/../../out",
        "/out",
        "C:/out",
        "\\\\server\\file",
        "a\\..\\out",
        "a/file:stream",
        "a/.. /file",
        "con.txt",
        "a/nul",
        "link",
    ] {
        let mut writer = ZipWriter::new(Cursor::new(vec![]));
        if path == "link" {
            writer
                .add_symlink(path, "..", SimpleFileOptions::default())
                .unwrap();
        } else {
            writer
                .start_file(path, SimpleFileOptions::default())
                .unwrap();
        }
        assert!(
            archive::unpack(writer.finish().unwrap()).is_err(),
            "accepted {path}"
        );
    }
}

#[test]
fn subset_keeps_nested_pins_but_removes_navigation_in_every_window() {
    let mut session = json!({
        "closedWindows":[1],"windows":[{"spaces":[{"tabs":[1],"closedTabs":[2]}]}],
        "spaces":[{"selected":"x","split":{},"archivedTabs":[1],
          "pinned":[{"url":"deep","homeURL":"home","title":"Title","backForward":{},"sessionState":"x"}],
          "tabs":[{"url":"loose"}],"tabItems":[{"tab":{"url":"loose"}},
           {"folder":{"name":"Outer","items":[{"folder":{"name":"Inner","items":[
             {"tab":{"url":"deep","homeURL":"pin","history":[1]}},{"tab":{"url":"loose"}}
           ]}}]}}]}]
    });
    let mut with_tabs = session.clone();
    session::filter(&mut with_tabs, &["spaces", "tabs"]).unwrap();
    assert_eq!(
        with_tabs["spaces"][0]["tabItems"].as_array().unwrap().len(),
        2
    );
    assert!(with_tabs["closedWindows"].is_null());
    assert!(with_tabs["spaces"][0]["pinned"][0]["backForward"].is_null());
    session::filter(&mut session, &["spaces", "history"]).unwrap();
    let s = &session["spaces"][0];
    assert_eq!(s["pinned"][0]["url"], "home");
    assert!(s["pinned"][0]["sessionState"].is_null());
    assert!(s["selected"].is_null() && s["split"].is_null());
    assert_eq!(s["tabs"], json!([{"url":"pin","homeURL":"pin","title":""}]));
    assert_eq!(
        s["tabItems"][0]["folder"]["items"][0]["folder"]["tabs"],
        s["tabs"]
    );
    assert_eq!(session["windows"][0]["spaces"][0], json!({"tabs":[]}));
}

#[test]
fn windows_backups_keep_portable_and_windows_payloads_separate() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let path = data.join("copy.tuffbackup");
    save(&data.join("session.json"), &snapshot(HERE))?;
    put(data, "Extensions/ublock-lite-1/rules", "built in");
    put(data, "Extensions/Shield/runtime.js", "built in");
    put(data, "Extensions/adding-test/manifest.json", "{}");
    put(data, "Extensions/mine/manifest.json", "{}");
    put(data, "downloads.json", "[]");
    put(data, "bookmarks.json", "{}");
    put(data, "passwords.sealed", "sealed");
    put(data, "passwords.protected", "device-only");
    put(data, "passwords.key", "stale key");
    let p = json!({"path":path,"items":["settings","spaces","tabs","bookmarks","passwords","extensions","downloads"]});
    run(data, &core, "backup.create", &p)?;
    let unpacked = archive::open(&path, None)?.unwrap();
    let folder = unpacked.path();
    let manifest = read(&folder.join("manifest.json"))?;
    assert_eq!(
        manifest["items"],
        json!(["settings", "spaces", "tabs", "bookmarks", "passwords"])
    );
    assert_eq!(manifest["windowsItems"], json!(["extensions", "downloads"]));
    assert_eq!(manifest["summaries"]["bookmarks"], "1 bookmark");
    assert_eq!(fs::read(folder.join("files/passwords.key"))?, vec![23; 32]);
    assert!(!folder.join("files/passwords.protected").exists());
    assert!(!folder.join("windows/Extensions/ublock-lite-1").exists());
    assert!(!folder.join("windows/Extensions/Shield").exists());
    assert!(!folder.join("windows/Extensions/adding-test").exists());
    assert!(
        folder
            .join("windows/Extensions/mine/manifest.json")
            .exists()
    );
    put(data, "bookmarks.json", "old");
    put(data, "Extensions/extra/file", "extra");
    put(data, "Extensions/mine/manifest.json", "changed");
    let staged = run(data, &core, "backup.restore", &p)?;
    assert_eq!(staged["staged"], true);
    assert_eq!(stored(data, "bookmarks.json"), "old");
    apply_pending(data)?;
    assert_eq!(stored(data, "bookmarks.json"), "{}");
    assert_eq!(stored(data, "Before Restore/bookmarks.json"), "old");
    assert_eq!(
        stored(data, "Before Restore/passwords.protected"),
        "device-only"
    );
    assert_eq!(stored(data, "Extensions/mine/manifest.json"), "{}");
    assert_eq!(
        stored(data, "Before Restore/Extensions/extra/file"),
        "extra"
    );
    assert_eq!(stored(data, "Extensions/ublock-lite-1/rules"), "built in");
    assert!(!data.join("Extensions/extra").exists());
    assert!(!data.join("PendingRestore").exists());
    let restored = read(&data.join("restored-items.json"))?;
    assert_eq!(restored, p["items"]);
    apply_pending(data)?;
    Ok(())
}

#[test]
fn incomplete_or_damaged_mac_inventory_never_replaces_local_data() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let path = data.join("copy.zip");
    let p = json!({"path":path});
    put(data, "history.json", "old");
    for history in [None, Some("broken"), Some("{}"), Some("[{}]")] {
        let mut pack = archive::Pack::new();
        pack.json(
            "manifest.json",
            &json!({"format":1,"items":["history","downloads","future"],"files":["history.json"]}),
        )?;
        if let Some(text) = history {
            pack.write("files/history.json", text.as_bytes())?;
        }
        pack.save(&path, None)?;
        assert_eq!(
            run(data, &core, "backup.open", &p)?["items"],
            json!(["history"])
        );
        assert!(run(data, &core, "backup.restore", &p).is_err());
        assert!(!data.join("PendingRestore").exists());
        assert_eq!(stored(data, "history.json"), "old");
    }
    let mut pack = archive::Pack::new();
    pack.json("manifest.json", &json!({"format":2}))?;
    pack.save(&path, None)?;
    assert!(
        run(data, &core, "backup.open", &p)
            .unwrap_err()
            .to_string()
            .contains("newer")
    );
    Ok(())
}

#[test]
fn mac_site_settings_round_trip() -> Result<()> {
    let tmp = tempdir()?;
    let path = tmp.path().join("sites.zip");
    let mut pack = archive::Pack::new();
    let sites = json!({"https://meet.example":{"zoom":1.25,"permissions":{
        "camera":"allow","geolocation":"block","popups":"allow","app:zoommtg":"allow","autoplay":"never","downloads":"allow"
    }}});
    sites::write(&mut pack, &sites)?;
    pack.save(&path, None)?;
    let contents = archive::open(&path, None)?.unwrap();
    assert_eq!(sites::read_mac(contents.path())?, sites);
    Ok(())
}

#[test]
fn restore_preserves_settings_omitted_on_the_mac() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let path = data.join("copy.zip");
    let mut pack = archive::Pack::new();
    pack.json("manifest.json", &json!({"format":1,"items":["settings"]}))?;
    pack.json(
        "settings.json",
        &json!({"theme":{"cardRadius":3},"general":{"animationSpeed":"slow"},"unknown":7}),
    )?;
    pack.save(&path, None)?;
    save(
        &data.join("settings.json"),
        &json!({"theme":{"grain":0.9},"windowsShortcuts":{"x":"Ctrl+Y"}}),
    )?;
    put(data, "my-filters.txt", "keep");
    run(data, &core, "backup.restore", &json!({"path":path}))?;
    apply_pending(data)?;
    let got = read(&data.join("settings.json"))?;
    assert_eq!(got["general"]["animationSpeed"], "relaxed");
    assert_eq!(got["windowsShortcuts"]["x"], "Ctrl+Y");
    assert_eq!(got["unknown"], 7);
    assert_eq!(got["theme"]["grain"], 0.9);
    assert_eq!(got["theme"]["cardRadius"], 3);
    assert_eq!(stored(data, "my-filters.txt"), "keep");
    Ok(())
}

#[test]
fn remap_profiles_before_applying_merged_cookie_sets() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let path = data.join("copy.zip");
    let mut pack = archive::Pack::new();
    save(&data.join("session.json"), &snapshot(HERE))?;
    pack.json(
        "manifest.json",
        &json!({"format":1,"items":["bookmarks","cookies"],"profiles":[
        {"id":THERE,"name":"personal"},{"id":THIRD,"name":"Work"}]}),
    )?;
    let cookie = |name: &str, value: &str| json!({"name":name,"value":value,"domain":".example","path":"/","secure":true,"httpOnly":true});
    pack.json(
        "cookies.json",
        &json!([
            {"profile":THERE,"cookies":[cookie("a","first")]},
            {"profile":THIRD,"shared":true,"cookies":[cookie("a","second"),cookie("b","other")]}
        ]),
    )?;
    pack.save(&path, None)?;
    let mut p = json!({"path":path});
    let request = run(data, &core, "backup.restore", &p)?;
    assert_eq!(request["mapping"]["map"][THERE], HERE);
    assert!(request["mapping"]["map"][THIRD].is_null());
    assert!(!data.join("PendingRestore").exists());
    p["map"] = json!({(THIRD):HERE});
    assert_eq!(run(data, &core, "backup.restore", &p)?["staged"], true);
    apply_pending(data)?;
    let moves = |method: &str, p: Value| {
        assert_eq!(method, "backup.move");
        assert_eq!(p["map"], json!({(THERE):HERE,(THIRD):HERE}));
        Ok(json!(true))
    };
    let result = run(data, &moves, "backup.finish", &json!({}))?;
    let set = &result["cookies"][0];
    assert_eq!(set["profile"], HERE);
    assert_eq!(set["shared"], true);
    assert_eq!(array(&set["cookies"]).len(), 2);
    assert_eq!(set["cookies"][0]["value"], "first");
    assert!(data.join("PendingRestore/cookies.json").exists());
    run(data, &core, "backup.ack", &json!({"cookies":true}))?;
    assert!(!data.join("PendingRestore").exists());
    Ok(())
}

#[test]
fn resume_or_roll_back_an_interrupted_legacy_journal() -> Result<()> {
    for complete in [true, false] {
        let tmp = tempdir()?;
        let data = tmp.path();
        put(data, "Before Restore/history.json", "original");
        put(data, "history.json", "replacement");
        put(data, "bookmarks.json", "extra");
        if complete {
            put(
                data,
                "PendingRestore/files/Extensions/mine/file",
                "extension",
            );
        }
        fs::create_dir_all(data.join("PendingRestore"))?;
        save(
            &data.join("PendingRestore/plan.json"),
            &json!({
                "started":true,"completed":[],"items":["extensions","history","bookmarks"],
                "replace":["history.json","bookmarks.json","Extensions\\mine"],
                "present":["history.json","Extensions\\mine"]
            }),
        )?;
        let outcome = apply_pending(data);
        if complete {
            outcome?;
            assert_eq!(stored(data, "history.json"), "replacement");
            assert_eq!(stored(data, "Before Restore/history.json"), "original");
            assert_eq!(stored(data, "Before Restore/bookmarks.json"), "extra");
            assert_eq!(stored(data, "Extensions/mine/file"), "extension");
        } else {
            assert!(outcome.is_err());
            assert_eq!(stored(data, "history.json"), "original");
            assert_eq!(stored(data, "bookmarks.json"), "extra");
        }
        assert!(!data.join("PendingRestore").exists());
    }
    Ok(())
}

#[test]
fn only_the_seven_newest_scheduled_backups_are_kept() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let folder = data.join("Automatic Backups");
    for n in 1..10 {
        put(
            &folder,
            &format!("Tuff Auto {n} {}.tuffbackup", Uuid::new_v4()),
            "old",
        );
    }
    put(&folder, "Tuff Auto mine.tuffbackup", "manual");
    let mut session = snapshot(HERE);
    session["closedTabs"] = json!([{"url":"private"}]);
    save(&data.join("session.json"), &session)?;
    put(data, "passwords.sealed", "secret");
    let status = run(
        data,
        &core,
        "backup.schedule",
        &json!({"frequency":"Daily"}),
    )?;
    let copies = create::copies(&folder)?;
    assert_eq!(copies.len(), 7);
    assert!(folder.join("Tuff Auto mine.tuffbackup").exists());
    let contents = archive::open(&copies[0].1, None)?.unwrap();
    let root = contents.path();
    assert!(!root.join("files/passwords.sealed").exists());
    assert!(read(&root.join("files/session.json"))?["closedTabs"].is_null());
    assert_eq!(
        read(&root.join("manifest.json"))?["items"],
        json!(AUTOMATIC)
    );
    let tick = run(data, &|_, _| panic!("too soon"), "backup.tick", &json!({}))?;
    assert_eq!(tick["last"], status["last"]);
    Ok(())
}

#[test]
fn file_import_unpacks_for_the_core_and_erases_temporary_files_on_failure() -> Result<()> {
    let tmp = tempdir()?;
    let path = tmp.path().join("export.ZIP");
    let mut pack = archive::Pack::new();
    pack.write("Export/bookmarks.html", b"export")?;
    pack.save(&path, None)?;
    let location = std::cell::RefCell::new(PathBuf::new());
    let ask = |method: &str, p: Value| {
        assert_eq!(method, "import.file");
        assert_eq!(p["profile"], HERE);
        let source = PathBuf::from(p["path"].as_str().unwrap());
        assert_eq!(stored(&source, "Export/bookmarks.html"), "export");
        location.replace(source);
        Err("unreadable".into())
    };
    assert!(
        run(
            tmp.path(),
            &ask,
            "import.pick",
            &json!({"path":path,"profile":HERE})
        )
        .is_err()
    );
    assert!(location.borrow().is_absolute());
    assert!(!location.borrow().exists());
    Ok(())
}

#[test]
fn invalid_pending_paths_are_set_aside_before_any_file_moves() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path().join("Data");
    put(tmp.path(), "outside", "safe");
    put(&data, "history.json", "keep");
    put(
        &data,
        "PendingRestore/plan.json",
        r#"{"items":["history"],"replace":["history.json","../outside"],"present":[]}"#,
    );
    assert!(apply_pending(&data).is_err());
    assert_eq!(stored(tmp.path(), "outside"), "safe");
    assert_eq!(stored(&data, "history.json"), "keep");
    assert!(!data.join("PendingRestore").exists());
    apply_pending(&data)?;
    Ok(())
}

#[test]
fn restoring_spaces_moves_only_the_local_lists_being_kept() -> Result<()> {
    let tmp = tempdir()?;
    let data = tmp.path();
    let path = data.join("copy.zip");
    let backup = snapshot(THERE);
    let mut pack = archive::Pack::new();
    pack.json(
        "manifest.json",
        &json!({"format":1,"items":["spaces","bookmarks"],"profiles":backup["profiles"]}),
    )?;
    pack.json("files/session.json", &backup)?;
    pack.save(&path, None)?;
    save(&data.join("session.json"), &snapshot(HERE))?;
    let mut p = json!({"path":path});
    let reply = run(data, &core, "backup.restore", &p)?;
    assert_eq!(reply["mapping"]["keepsLocal"], true);
    assert_eq!(reply["mapping"]["items"], json!(["history", "passwords"]));
    assert_eq!(reply["mapping"]["map"][HERE], THERE);
    p["map"] = reply["mapping"]["map"].clone();
    assert_eq!(run(data, &core, "backup.restore", &p)?["staged"], true);
    apply_pending(data)?;
    assert_eq!(
        read(&data.join("session.json"))?["spaces"][0]["tabs"],
        json!([])
    );
    assert!(
        run(
            data,
            &|_, _| Err("not running".into()),
            "backup.finish",
            &json!({})
        )
        .is_err()
    );
    assert!(data.join("PendingRestore/kept-profiles.json").exists());
    run(data, &core, "backup.finish", &json!({}))?;
    assert!(!data.join("PendingRestore").exists());
    Ok(())
}

#[test]
fn browser_import_preserves_the_layout_and_reports_locked_passwords() -> Result<()> {
    let tmp = tempdir()?;
    let request = json!({"profile":HERE,"source":"source","from":"from","kinds":["tabs","bookmarks","passwords"]});
    let answer = json!({
        "counts":{"bookmarks":1},"problems":["History unavailable."],"locked":true,
        "open":{"pinned":[{"url":"https://pin.example"}],"tabs":[{"url":"https://example.org"}],
                "groups":[{"name":"New","tabs":[{"url":"https://group.example"}]}]},
        "layout":{"spaces":[{"name":"Imported"}]},
    });
    let reply = run(
        tmp.path(),
        &|method, p| {
            assert_eq!(method, "import.run");
            assert_eq!(p, request);
            Ok(answer.clone())
        },
        "import.run",
        &request,
    )?;
    assert_eq!(reply["profile"], HERE);
    assert_eq!(reply["tabs"][1]["url"], "https://group.example");
    assert_eq!(reply["cookies"], json!([]));
    for key in ["open", "layout", "counts", "problems", "locked"] {
        assert_eq!(reply[key], answer[key]);
    }
    Ok(())
}
