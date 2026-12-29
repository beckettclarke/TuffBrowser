use super::*;

#[test]
fn complete_defaults_round_trip() {
    let settings = defaults();
    assert_eq!(settings["theme"]["tintHex"], "#0E1A1C");
    assert_eq!(settings["privacy"]["upgradeToHTTPS"], true);
    assert_eq!(settings["privacy"]["javaScript"], true);
    assert_eq!(settings["general"]["sleepAfterMinutes"], 30);
    assert_eq!(normalize(Value::Null), settings);
    assert_eq!(normalize(json!({})), settings);
    assert_eq!(normalize(settings.clone()), settings);
}

#[test]
fn migrate_old_appearance_speed_and_agent_once() {
    let before = normalize(
        json!({"theme":{"appearance":"Light"},"general":{"animationSpeed":"fast"},
        "advanced":{"customUserAgent":"Previous version"}}),
    );
    assert_eq!(before["theme"]["appearance"], "auto");
    assert_eq!(before["theme"]["pageAppearance"], "light");
    assert_eq!(before["advanced"]["userAgent"], "custom");
    assert_eq!(before["general"]["animationSpeed"], "snappy");
    assert_eq!(normalize(before.clone()), before);
    let after = normalize(
        json!({"theme":{"appearance":"light","pageAppearance":"dark"},
        "advanced":{"userAgent":"safari","customUserAgent":"Previous version"}}),
    );
    assert_eq!(after["theme"]["appearance"], "light");
    assert_eq!(after["theme"]["pageAppearance"], "dark");
    assert_eq!(after["advanced"]["userAgent"], "safari");
}

#[test]
fn malformed_values_do_not_discard_good_settings_or_other_platforms() {
    let settings = normalize(json!({
        "tabs":{"layout":"HORIZONTAL","incognitoLayout":"invalid","extra":{"foo":1}},
        "theme":{"style":"unknown","tintHex":"red","grain":-1,"cardInset":300},
        "general":{"sidebarWidth":-100,"restoreSession":"false"},
        "privacy":{"javaScript":false,"adBlockAllowlist":[" Example.org ","example.org",42,"*"],
            "speechMicrophones":[{"id":"system","name":"System input"},null]},
        "downloads":true, "shortcuts":{"unknown":"kept"}, "windowsShortcuts":{"reload":42,"future":"Ctrl+X"}
    }));
    assert_eq!(settings["tabs"]["layout"], "horizontal");
    assert_eq!(settings["tabs"]["incognitoLayout"], "vertical");
    assert_eq!(settings["tabs"]["extra"]["foo"], 1);
    assert_eq!(settings["theme"]["style"], "glass");
    assert_eq!(settings["theme"]["tintHex"], defaults()["theme"]["tintHex"]);
    assert_eq!(settings["theme"]["grain"].as_f64(), Some(0.));
    assert_eq!(settings["theme"]["cardInset"].as_f64(), Some(20.));
    assert_eq!(settings["general"]["sidebarWidth"].as_f64(), Some(200.));
    assert_eq!(settings["privacy"]["javaScript"], false);
    assert_eq!(
        settings["privacy"]["adBlockAllowlist"],
        json!(["example.org"])
    );
    assert_eq!(
        settings["privacy"]["speechMicrophones"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(settings["downloads"], defaults()["downloads"]);
    assert_eq!(settings["shortcuts"]["unknown"], "kept");
    assert_eq!(settings["windowsShortcuts"], json!({"future":"Ctrl+X"}));
}

#[test]
fn unique_commands_and_default_bindings() {
    let mut ids = HashSet::new();
    let mut keys = HashSet::new();
    assert_eq!(COMMANDS.len(), 98);
    for cmd in COMMANDS.iter() {
        assert!(ids.insert(&cmd.id));
        for key in std::iter::once(&cmd.keys)
            .chain(&cmd.also)
            .filter(|s| !s.is_empty())
        {
            let normalized = normalize_keys(key).unwrap();
            assert!(!normalized.contains("Ctrl+Alt+"));
            assert!(keys.insert(normalized));
            assert_eq!(shortcut(&Value::Null, key).as_ref(), Some(&cmd.id));
        }
    }
}

#[test]
fn aliases_and_custom_shortcuts() {
    let settings = defaults();
    assert_eq!(
        shortcut(&settings, " Shift + ctrl + t ").as_deref(),
        Some("reopenTab")
    );
    assert_eq!(shortcut(&settings, "Ctrl++").as_deref(), Some("zoomIn"));
    assert_eq!(shortcut(&settings, "F5").as_deref(), Some("reload"));
    assert_eq!(shortcut(&settings, "Ctrl+Y"), None);
    let settings =
        json!({"windowsShortcuts":{"split":"Ctrl+T","reload":"","gone":"Ctrl+Q","mute":"Ctrl+L"}});
    assert_eq!(shortcut(&settings, "Ctrl+T").as_deref(), Some("split"));
    assert_eq!(shortcut(&settings, "Ctrl+\\"), None);
    assert_eq!(shortcut(&settings, "F5"), None);
    assert_eq!(shortcut(&settings, "Ctrl+Q"), None);
    let list = commands(&settings);
    let command = |id: &str| {
        list.as_array()
            .unwrap()
            .iter()
            .find(|v| v["id"] == id)
            .unwrap()
    };
    assert_eq!(command("newTab")["keys"], "");
    assert_eq!(command("newTab")["reserved"], true);
    assert_eq!(command("openLocation")["keys"], "Alt+D");
    assert_eq!(command("openLocation")["also"], json!(["F6"]));
}

#[test]
fn trusted_document_is_bounded_and_contains_no_active_user_markup() {
    let hostile = "</script><script>bad()</script>";
    let settings = normalize(json!({
        "advanced":{"customUserAgent":hostile},
        "privacy":{"adBlockAllowlist":(0..20000).map(|i|format!("{i}.example.org")).collect::<Vec<_>>()},
        "macOnly":"private-setting".repeat(200000)
    }));
    let document = html(&settings, hostile);
    assert!(document.encode_utf16().count() * 2 < 2_000_000);
    assert!(!document.contains(hostile));
    assert!(!document.contains("private-setting"));
    assert!(document.contains("default-src 'none'"));
    assert!(!document.contains(".innerHTML"));
    assert!(!document.contains("passwords.reveal"));
    assert!(!document.contains("cards.reveal"));
}

#[test]
fn every_index_entry_names_a_known_page() {
    let doc = html(&defaults(), "general");
    assert_eq!(doc.matches("<article ").count(), 20);
    let index: Vec<Value> = serde_json::from_str(include_str!("search.json")).unwrap();
    // The index itself is embedded in the document. Exclude it so stale
    // results can't satisfy the check with their own displayed label.
    let content = doc
        .replace(include_str!("search.json"), "")
        .replace("&amp;", "&");
    let mut titles = HashSet::new();
    for entry in &index {
        let id = entry[0].as_str().unwrap();
        let root = id.split('/').next().unwrap();
        assert!(doc.contains(&format!("id='page-{root}'")));
        assert!(titles.insert((id, entry[1].as_str().unwrap())));
        if let Some(target) = entry[3].as_str() {
            let title = target.strip_prefix("group:").unwrap_or(target);
            assert!(content.contains(title), "Missing settings target: {target}");
        }
    }
}

#[test]
fn backup_and_import_keep_reporting_choice_local() {
    for sharing in [true, false] {
        let mut current = defaults();
        current["privacy"]["shareUsageStats"] = json!(sharing);
        let incoming = json!({"theme":{},"privacy":{"shareUsageStats":!sharing,"blockAds":false}});
        let merged = merge(current, incoming).unwrap();
        assert_eq!(merged["privacy"]["shareUsageStats"], sharing);
        assert_eq!(merged["privacy"]["blockAds"], false);
    }
}

#[test]
fn ctrl_click_obeys_foreground_preference_and_shift_reverses_it() {
    for foreground in [false, true] {
        let prefs = json!({"tabs":{"foregroundLinks":foreground}});
        assert_eq!(background_link(&prefs, &json!({"ctrl":true})), !foreground);
        assert_eq!(
            background_link(&prefs, &json!({"ctrl":true,"shift":true})),
            foreground
        );
        assert!(!background_link(&prefs, &json!({"shift":true})));
        assert!(background_link(&prefs, &json!({"background":true})));
    }
}
