use super::*;
const SITE: &str = "https://example.org";

#[test]
fn choices_are_per_origin_and_private_overrides_never_reach_disk() {
    let dir = tempfile::tempdir().unwrap();
    let sites = Sites::new(dir.path());
    sites
        .service(
            "sites.set",
            &json!({"origin":"https://EXAMPLE.org:443/page","key":"camera","value":"allow"}),
        )
        .unwrap();
    assert_eq!(sites.decision(SITE, "camera", true), Some(true));
    for other in [
        "https://example.org:8443",
        "http://example.org",
        "https://a.example.org",
        "file:///tmp",
        "blob:https://example.org/id",
    ] {
        assert_eq!(sites.decision(other, "camera", false), None);
    }
    sites.set(SITE, "camera", &json!("block"), true).unwrap();
    assert_eq!(sites.decision(SITE, "camera", true), Some(false));
    assert_eq!(
        Sites::new(dir.path()).decision(SITE, "camera", true),
        Some(true)
    );
    sites.set(SITE, "camera", &Value::Null, true).unwrap();
    assert_eq!(sites.decision(SITE, "camera", true), None);
    sites.forget_private();
    assert_eq!(sites.decision(SITE, "camera", true), Some(true));
}

#[test]
fn location_block_allows_explicit_exceptions_and_resets() {
    let dir = tempfile::tempdir().unwrap();
    let s = Sites::new(dir.path());
    s.configure(&json!({"privacy":{"blockLocationRequests":true}}));
    assert_eq!(s.decision(SITE, "geolocation", false), Some(false));
    s.set(SITE, "geolocation", &json!("allow"), false).unwrap();
    assert_eq!(s.decision(SITE, "geolocation", false), Some(true));
    s.set(SITE, "zoom", &json!(1.5), false).unwrap();
    s.set(SITE, "geolocation", &Value::Null, false).unwrap();
    assert_eq!(s.decision(SITE, "geolocation", false), Some(false));
    assert_eq!(s.zoom(SITE, false), Some(1.5));
    assert_eq!(
        s.service("sites.list", &Value::Null).unwrap(),
        json!([{"origin":SITE,"zoom":1.5,"permissions":{}}])
    );
    s.service("sites.remove", &json!({"origin":SITE})).unwrap();
    assert_eq!(
        Sites::new(dir.path())
            .service("sites.list", &Value::Null)
            .unwrap(),
        json!([])
    );
}

#[test]
fn invalid_choices_and_damaged_files_are_not_written() {
    let dir = tempfile::tempdir().unwrap();
    let s = Sites::new(dir.path());
    assert!(
        s.set("file:///tmp", "camera", &json!("allow"), false)
            .is_err()
    );
    assert!(s.set(SITE, "zoom", &json!(0), false).is_err());
    assert!(s.set(SITE, "camera", &json!("always"), false).is_err());
    let file = dir.path().join("sites.json");
    assert!(!file.exists());
    fs::write(&file, "broken").unwrap();
    assert!(
        Sites::new(dir.path())
            .set(SITE, "camera", &json!("allow"), false)
            .is_err()
    );
    assert_eq!(fs::read_to_string(file).unwrap(), "broken");
}

#[test]
fn mods_only_apply_to_the_site_and_subdomains() {
    let dir = tempfile::tempdir().unwrap();
    let s = Sites::new(dir.path());
    s.service("sites.mods.set",&json!({"host":"https://www.Example.org/path","css":"a {}","js":"document.title = 'ready';","zappedSelectors":["#hide"]})).unwrap();
    let s = Sites::new(dir.path());
    let start = s.mod_script(SITE, false, false).unwrap();
    assert!(start.contains("#hide { display: none !important; }"));
    assert!(!start.contains("document.title"));
    let ready = s.mod_script("https://a.example.org", true, false).unwrap();
    assert!(ready.contains("document.title"));
    assert!(ready.contains("https://a.example.org"));
    for other in [
        "file://example.org",
        "https://notexample.org",
        "https://example.org.invalid",
    ] {
        assert!(s.mod_script(other, true, false).is_none());
    }
    s.service(
        "sites.mods.set",
        &json!({"host":"*.example.org","enabled":false}),
    )
    .unwrap();
    assert!(s.mod_script(SITE, true, false).is_none());
}

#[test]
fn autoplay_script_uses_only_the_effective_autoplay_settings() {
    let dir = tempfile::tempdir().unwrap();
    let sites = Sites::new(dir.path());
    sites
        .set(
            "https://private.example",
            "notifications",
            &json!("block"),
            false,
        )
        .unwrap();
    assert!(sites.autoplay_script(false).is_empty());
    sites.set(SITE, "autoplay", &json!("muted"), false).unwrap();
    let script = sites.autoplay_script(false);
    assert!(script.contains(r#""https://example.org":"muted""#));
    assert!(!script.contains("private.example"));
    sites.set(SITE, "autoplay", &json!("allow"), true).unwrap();
    assert!(sites.autoplay_script(true).is_empty());
    assert_eq!(sites.autoplay_script(false), script);
    sites.configure(&json!({"privacy":{"autoplay":"never"}}));
    assert!(
        sites
            .autoplay_script(true)
            .contains(r#""https://example.org":"allow""#)
    );
    sites.forget_private();
    assert!(
        sites
            .autoplay_script(true)
            .contains(r#""https://example.org":"muted""#)
    );
}

#[test]
fn dialog_length_is_limited_on_character_boundaries() {
    let limit = "🦀".repeat(3000);
    assert_eq!(limited(&limit), limit);
    assert_eq!(limited(&format!("{limit}x")), format!("{limit}…"));
}

#[test]
fn site_mod_edits_preserve_hidden_selectors_and_the_original_id() {
    let dir = tempfile::tempdir().unwrap();
    let sites = Sites::new(dir.path());
    sites
        .service(
            "sites.mods.set",
            &json!({"host":"*.example.org","zappedSelectors":[".ad"],"enabled":false}),
        )
        .unwrap();
    let id = sites.service("sites.mods.list", &json!({})).unwrap()[0]["id"].clone();
    sites
        .service(
            "sites.mods.set",
            &json!({"id":id,"host":"new.example/path","js":"document.title = 'hello';"}),
        )
        .unwrap();
    let list = sites.service("sites.mods.list", &json!({})).unwrap();
    assert_eq!(list.as_array().unwrap().len(), 1);
    assert_eq!(list[0]["host"], "new.example");
    assert_eq!(list[0]["zappedSelectors"], json!([".ad"]));
    assert_eq!(list[0]["enabled"], false);
    assert_eq!(list[0]["id"], id);
    sites
        .service("sites.mods.remove", &json!({"id":id}))
        .unwrap();
    assert_eq!(
        sites.service("sites.mods.list", &json!({})).unwrap(),
        json!([])
    );
}

#[test]
fn existing_windows_data_survives_edits_and_private_zoom_is_temporary() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("sites.json");
    fs::write(&file, "\u{feff}{\"https://example.org\":{\"zoom\":1.5,\"permissions\":{\"camera\":\"allow\"},\"extraField\":1}}").unwrap();
    let sites = Sites::new(dir.path());
    assert_eq!(sites.zoom(SITE, true), Some(1.5));
    sites.set_zoom(SITE, Some(2.0), true).unwrap();
    sites.set_zoom(SITE, Some(1.25), false).unwrap();
    assert_eq!(sites.zoom(SITE, true), Some(2.0));
    sites.forget_private();
    assert_eq!(sites.zoom(SITE, true), Some(1.25));
    let saved: Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert_eq!(saved[SITE]["extraField"], 1);
    assert_eq!(saved[SITE]["permissions"]["camera"], "allow");
}

#[test]
fn site_popup_choices_override_both_global_defaults() {
    let dir = tempfile::tempdir().unwrap();
    let sites = Sites::new(dir.path());
    assert!(!sites.automatic_popups(SITE, false));
    sites.set(SITE, "popups", &json!("allow"), false).unwrap();
    assert!(sites.automatic_popups(SITE, false));
    sites.configure(&json!({"privacy":{"blockPopups":false}}));
    sites.set(SITE, "popups", &json!("block"), false).unwrap();
    assert!(!sites.automatic_popups(SITE, false));
    assert!(sites.automatic_popups("https://other.example", false));
}

#[test]
fn zoom_uses_the_destination_site_and_defaults_after_a_private_reset() {
    let dir = tempfile::tempdir().unwrap();
    let sites = Sites::new(dir.path());
    let settings = json!({"advanced":{"defaultZoom":1.25}});
    sites.set_zoom(SITE, Some(1.5), false).unwrap();
    assert_eq!(sites.page_zoom(&settings, SITE, true), 1.5);
    assert_eq!(
        sites.page_zoom(&settings, "https://other.example/", true),
        1.25
    );
    sites.set_zoom(SITE, None, true).unwrap();
    assert_eq!(sites.page_zoom(&settings, SITE, true), 1.25);
    assert_eq!(sites.page_zoom(&settings, SITE, false), 1.5);
    sites.forget_private();
    assert_eq!(sites.page_zoom(&settings, SITE, true), 1.5);
}
