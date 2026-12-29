use super::*;
use std::io::Cursor;

fn fixture(folder: &Path) -> Value {
    let manifest = json!({
        "manifest_version":3,"name":"__MSG_name__","version":"1.0","default_locale":"en",
        "action":{"default_popup":"popup.html"},"options_ui":{"page":"ui/options.html"},
        "permissions":["tabs","storage","activeTab"],"optional_permissions":["history"],
        "host_permissions":["<all_urls>"],"optional_host_permissions":["https://optional.example/*"],
        "content_scripts":[
            {"matches":["https://*.example.org/news/*"],"js":["content.js"]},
            {"matches":["file:///*","https://other.example/*"],"js":["other.js"]}
        ],
        "key":"not a trusted identity","update_url":"https://example.org"
    });
    fs::create_dir_all(folder.join("_locales/en")).unwrap();
    save(
        &folder.join("_locales/en/messages.json"),
        &json!({"NAME":{"message":"A test extension"}}),
    )
    .unwrap();
    save(&folder.join("manifest.json"), &manifest).unwrap();
    manifest
}

fn prepare(root: &Path, source: &Path) -> Review {
    Source::Local(source.to_owned(), None)
        .prepare(root, 140)
        .unwrap()
        .unwrap()
}

#[test]
fn review_is_one_use_and_installs_only_the_copy_approved() {
    let data = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    let host =
        crate::core::Process::launch(&data.path().join("absent"), data.path(), data.path(), false);
    let mut manager = Extensions::new(data.path(), host.client.clone());
    let mut manifest = fixture(source.path());
    let review = prepare(&manager.catalog.root, source.path());
    let token = review.token.clone();
    let stage = review.stage.path().to_owned();
    manager.review = Some(review);
    let status = manager.action("extensions.status", &json!({})).unwrap();
    assert_eq!(status["review"]["name"], "A test extension");
    assert_eq!(
        status["review"]["permissions"][0],
        "Read and change data on all websites"
    );
    assert_eq!(manager.list(), json!([]));
    assert!(
        manager
            .action("extensions.confirm", &json!({"allow":true,"token":"wrong"}))
            .is_err()
    );
    manager
        .action("extensions.confirm", &json!({"allow":false,"token":token}))
        .unwrap();
    assert!(!stage.exists());
    assert_eq!(manager.list(), json!([]));

    let review = prepare(&manager.catalog.root, source.path());
    let id = review.entry.id().to_owned();
    let confirm = json!({"token":review.token,"allow":true});
    manager.review = Some(review);
    manifest["permissions"] = json!(["history"]);
    save(&source.path().join("manifest.json"), &manifest).unwrap();
    manager.action("extensions.confirm", &confirm).unwrap();
    assert!(manager.action("extensions.confirm", &confirm).is_err());
    assert!(
        !manager.list()[0]["permissions"]
            .as_array()
            .unwrap()
            .contains(&json!("history"))
    );
    assert!(manager.list()[0].get("path").is_none());
    assert_eq!(manager.running("profile", true), json!([]));
    let set = |manager: &mut Extensions, key: &str, value: bool| {
        manager
            .action("extensions.set", &json!({"id":id,"key":key,"value":value}))
            .unwrap();
    };
    assert!(
        manager
            .action("extensions.open", &json!({"id":id,"isPrivate":true}))
            .is_err()
    );
    set(&mut manager, "allowIncognito", true);
    assert_eq!(
        manager
            .action("extensions.open", &json!({"id":id,"isPrivate":true}))
            .unwrap(),
        format!("chrome-extension://{id}/popup.html")
    );
    set(&mut manager, "enabled", false);
    let mut reopened = Extensions::new(data.path(), host.client.clone());
    assert_eq!(reopened.list()[0]["enabled"], false);
    assert_eq!(reopened.running("profile", false), json!([]));
    set(&mut reopened, "enabled", true);
    reopened
        .action("extensions.remove", &json!({"id":id}))
        .unwrap();
    assert!(!reopened.catalog.root.join(&id).exists());
    assert!(source.path().join("manifest.json").exists());
    assert!(Catalog::load(data.path()).entries.is_empty());
}

#[test]
fn permission_changes_apply_to_hosts_and_scripts_without_expanding_either() {
    let data = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    fixture(source.path());
    let review = prepare(data.path(), source.path());
    let mut entry = review.entry;
    let all = entry.limited();
    assert!(all.get("optional_permissions").is_none());
    assert!(all.get("optional_host_permissions").is_none());
    assert!(all.get("update_url").is_none());
    assert_eq!(
        all["host_permissions"],
        json!(["http://*/*", "https://*/*"])
    );
    assert_eq!(
        all["content_scripts"][1]["matches"],
        json!(["https://other.example/*"])
    );
    entry.set("deniedPermissions", &json!(["tabs"])).unwrap();
    entry.set("siteAccess", &json!("specific")).unwrap();
    entry
        .set(
            "allowedSites",
            &json!([
                "a.example.org",
                "https://example.org/*",
                "http://other.example/*"
            ]),
        )
        .unwrap();
    let specific = entry.limited();
    assert_eq!(specific["permissions"], json!(["storage"]));
    assert_eq!(specific["content_scripts"].as_array().unwrap().len(), 1);
    assert_eq!(
        specific["content_scripts"][0]["matches"],
        json!(["https://a.example.org/news/*", "https://example.org/news/*"])
    );
    assert!(entry.set("allowedSites", &json!(["file:///*"])).is_err());
    assert!(entry.set("id", &json!("../out")).is_err());
    entry.set("siteAccess", &json!("none")).unwrap();
    let limited = entry.limited();
    assert_eq!(limited["host_permissions"], json!([]));
    assert!(limited.get("content_scripts").is_none());
    entry.record["siteAccess"] = json!(2);
    assert_eq!(entry.limited()["host_permissions"], json!([]));
    entry.manifest["action"]["default_popup"] = json!("https://other.example");
    assert_eq!(entry.page(false), None);
}

#[test]
fn changing_source_or_registry_cannot_replace_another_extension() {
    let data = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    fixture(source.path());
    let mut catalog = Catalog::load(data.path());
    let review = prepare(&catalog.root, source.path());
    let id = catalog.install(review).unwrap();
    let mut second = Source::for_entry(catalog.find(&id).unwrap())
        .unwrap()
        .prepare(&catalog.root, 140)
        .unwrap()
        .unwrap();
    assert_eq!(second.entry.id(), id);
    second.entry.record["source"] = json!("chrome");
    assert!(catalog.install(second).is_err());
    assert_eq!(catalog.find(&id).unwrap().record["source"], "unpacked");
    let list = data.path().join("extensions.json");
    fs::write(&list, "bad metadata").unwrap();
    let mut damaged = Catalog::load(data.path());
    let third = prepare(&damaged.root, source.path());
    let folder = damaged.root.join(third.entry.id());
    assert!(damaged.install(third).is_err());
    assert!(!folder.exists());
    assert_eq!(fs::read_to_string(list).unwrap(), "bad metadata");
}

#[test]
fn archive_rejects_paths_outside_the_extension_and_device_names() {
    let data = tempfile::tempdir().unwrap();
    for name in [
        "../outside",
        "dir/../../outside",
        "C:/outside",
        "safe:other",
        "x/CON.txt",
        "dir\\outside",
        "file.",
        "/root",
    ] {
        let mut archive = zip::ZipWriter::new(Cursor::new(Vec::new()));
        archive
            .start_file(name, zip::write::SimpleFileOptions::default())
            .unwrap();
        archive.write_all(b"a").unwrap();
        let bytes = archive.finish().unwrap().into_inner();
        assert!(package::unzip(&bytes, data.path()).is_err(), "{name}");
    }
}

#[test]
fn only_store_addresses_or_bare_chrome_ids_are_accepted() {
    let id = "ddkjiahejlhfcafbddmgiahcphecmpfh";
    for (host, source) in [
        ("chromewebstore.google.com", "chrome"),
        ("microsoftedge.microsoft.com", "edge"),
    ] {
        assert_eq!(
            package::store(&format!("https://{host}/addons/detail/sample/{id}?hl=en")),
            Some((source, id.into()))
        );
    }
    assert_eq!(package::store(id), Some(("chrome", id.into())));
    assert!(package::store(&format!("https://example.org/{id}")).is_none());
    assert!(package::store(&format!("http://chromewebstore.google.com/{id}")).is_none());
}

#[test]
fn builtins_use_privacy_settings_and_filter_changes_without_page_access() {
    let dir = tempfile::tempdir().unwrap();
    let mut blocker = blocker::Blocker::new(dir.path());
    assert!(blocker.shield);
    let shield: Value =
        serde_json::from_slice(&fs::read(dir.path().join("Shield/manifest.json")).unwrap())
            .unwrap();
    assert!(shield.get("content_scripts").is_none());
    assert_eq!(
        package::id(shield["key"].as_str().unwrap()).unwrap(),
        SHIELD
    );
    let settings = json!({"privacy":{"regionalFilterLists":["ja","fr","unknown"],"adBlockAllowlist":["a.org"],
        "globalPrivacyControl":true},"mods":{"hideCookieBanners":true},"advanced":{"minimumFontSize":16}});
    let filters =
        "a.org##.ad\na.org##.ad\na.org##+js(noop)\na.org##div:has-text(ad)\n||ads.example^";
    assert!(blocker.configure(&settings, filters));
    assert!(!blocker.configure(&settings, filters));
    assert_eq!(
        blocker.options["lists"],
        json!(["fra-0", "jpn-1", "annoyances-cookies"])
    );
    assert_eq!(blocker.options["hidden"], json!([["a.org", [".ad"]]]));
    assert_eq!(blocker.options["allowed"], json!(["a.org"]));
    assert_eq!(blocker.rules, json!({"size":16,"gpc":true}));
    assert!(blocker.configure(&json!({"privacy":{"blockAds":false}}), ""));
    assert!(!blocker.enabled());
    assert_eq!(blocker.options["hidden"], json!([]));
}

#[test]
fn automatic_updates_require_same_store_id_and_unchanged_scope() {
    let root = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    fixture(source.path());
    let mut old = prepare(root.path(), source.path()).entry;
    old.record["source"] = json!("chrome");
    let mut new = old.clone();
    assert!(!updates::eligible(&old, &new));
    new.record["version"] = json!("1.10");
    new.manifest["version"] = json!("1.10");
    assert!(updates::eligible(&old, &new));
    assert!(package::newer("1.10", "1.9"));
    assert!(!package::newer("1.0", "1"));
    assert!(!package::newer("bogus", "1"));
    let mut changed = new.clone();
    changed.manifest["content_scripts"][0]["matches"] = json!(["https://*/*"]);
    assert!(!updates::eligible(&old, &changed));
    changed = new.clone();
    changed.manifest["permissions"] = json!(["history"]);
    assert!(!updates::eligible(&old, &changed));
    new.record["id"] = json!("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    assert!(!updates::eligible(&old, &new));
}

#[test]
fn filters_round_trip_and_profile_limits_survive_reload() {
    let data = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    let host =
        crate::core::Process::launch(&data.path().join("absent"), data.path(), data.path(), false);
    let mut manager = Extensions::new(data.path(), host.client.clone());
    manager.configure(&json!({"privacy":{"blockAds":false}}));
    let rules = "||ad.example^\nfoo.example##.ad";
    manager
        .action("filters.save", &json!({"text":rules}))
        .unwrap();
    fixture(source.path());
    let review = prepare(&manager.catalog.root, source.path());
    let id = manager.catalog.install(review).unwrap();
    let profile = "FE837244-7661-4C59-9FC8-0D2BA8576561";
    let active = |v| json!({"id":id,"key":"linkedTo","value":v});
    manager
        .action("extensions.set", &active(json!([profile])))
        .unwrap();
    let restored = Extensions::new(data.path(), host.client.clone());
    assert_eq!(restored.filters, rules);
    assert_eq!(restored.running("different", false), json!([]));
    assert_eq!(
        restored.running("fe83724476614c599fc80d2ba8576561", false)[0]["id"],
        id
    );
}

#[test]
fn unpacked_chromium_manifest_accepts_comments_without_altering_urls() {
    let data = tempfile::tempdir().unwrap();
    let source = tempfile::tempdir().unwrap();
    let text = r#"{
        // Local extension
        "manifest_version": 3, "name": "Example", "version": "1.2",
        "host_permissions": ["https://example.org/*", /* a site */ ],
        "description": "Use \"example\" // /* text */",
    }"#;
    fs::write(source.path().join("manifest.json"), text).unwrap();
    let review = prepare(data.path(), source.path());
    assert_eq!(
        review.entry.record["description"],
        r#"Use "example" // /* text */"#
    );
    assert_eq!(
        review.entry.manifest["host_permissions"],
        json!(["https://example.org/*"])
    );
}

#[test]
#[ignore = "requires Mozilla's live store"]
fn stage_firefox_addon_from_store() {
    let data = tempfile::tempdir().unwrap();
    let catalog = Catalog::load(data.path());
    let source = Source::from_link(
        "https://addons.mozilla.org/firefox/addon/simple-translate/",
        &catalog,
    )
    .unwrap();
    let review = source.prepare(&catalog.root, 140).unwrap().unwrap();
    assert_eq!(review.entry.record["source"], "firefox");
    assert_eq!(review.entry.record["storeId"], "simple-translate");
    assert_eq!(review.entry.manifest["manifest_version"], 3);
    assert!(catalog.entries.is_empty());
}

#[test]
fn firefox_links_require_a_mozilla_addon_page() {
    for page in [
        "firefox/addon/sample-1/",
        "en-US/firefox/addon/sample-1/?utm=x",
        "fr/firefox/addon/sample-1/reviews/",
        "firefox/addon/sample%2D1",
    ] {
        assert_eq!(
            package::store(&format!("https://addons.mozilla.org/{page}")),
            Some(("firefox", "sample-1".into()))
        );
    }
    for url in [
        "http://addons.mozilla.org/firefox/addon/sample/",
        "https://example.org/firefox/addon/sample/",
        "https://addons.mozilla.org/firefox/extensions/",
        "https://addons.mozilla.org/firefox/downloads/file/1/addon.xpi",
        "https://addons.mozilla.org/firefox/addon/a%2Fb/",
        "https://addons.mozilla.org:3000/firefox/addon/sample/",
        "https://addons.mozilla.org/firefox/addon/",
    ] {
        assert!(package::store(url).is_none(), "{url}");
    }
}

#[test]
fn mv2_conversion_keeps_scripts_local_and_permissions_reviewable() {
    let root = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let m = json!({
        "manifest_version":2, "name":"Example", "version":"1",
        "applications":{"gecko":{"id":"example@example.org"}},
        "permissions":["menus","storage","https://*.example.org/*"],
        "optional_permissions":["tabs","https://optional.example/*"],
        "browser_action":{"default_popup":"p.html","default_icon":"i.svg"},
        "icons":{"16":"i.svg","32":"i.png"},"options_ui":{"page":"p.html","browser_style":true},
        "background":{"scripts":["a.js","b.js"],"persistent":false},
        "web_accessible_resources":["i.png"],
        "content_security_policy":"script-src 'self'; object-src 'self'",
        "content_scripts":[{"matches":["https://*.example.org/docs/*"],"js":["a.js"]}],
        "commands":{"_execute_browser_action":{"suggested_key":{"default":"Alt+Shift+O"}}}
    });
    let mut archive = zip::ZipWriter::new(Cursor::new(Vec::new()));
    for (name, bytes) in [
        ("manifest.json", serde_json::to_vec(&m).unwrap()),
        ("a.js", b"browser.storage.local.get('theme');".to_vec()),
        ("b.js", b"browser.menus.removeAll();".to_vec()),
        (
            "p.html",
            b"<!doctype html><script src='a.js'></script>".to_vec(),
        ),
    ] {
        archive
            .start_file(name, zip::write::SimpleFileOptions::default())
            .unwrap();
        archive.write_all(&bytes).unwrap();
    }
    let path = dir.path().join("user.xpi");
    fs::write(&path, archive.finish().unwrap().into_inner()).unwrap();
    let review = prepare(root.path(), &path);
    assert_eq!(review.details()["source"], "unpacked");
    assert_eq!(
        review.details()["permissions"],
        json!([
            "Read and change data on https://*.example.org/*",
            "Read and change data on https://*.example.org/docs/*",
            "Add items to the right-click menu",
            "Keep its own data"
        ])
    );
    let mut entry = review.entry;
    let m = &entry.manifest;
    assert_eq!(m["manifest_version"], 3);
    assert_eq!(m["permissions"], json!(["contextMenus", "storage"]));
    assert_eq!(m["optional_permissions"], json!(["tabs"]));
    assert_eq!(
        m["optional_host_permissions"],
        json!(["https://optional.example/*"])
    );
    assert_eq!(m["background"], json!({"service_worker":"tuff-worker.js"}));
    assert_eq!(m["action"], json!({"default_popup":"p.html"}));
    assert_eq!(m["icons"], json!({"32":"i.png"}));
    assert!(m.get("applications").is_none());
    assert_eq!(
        m["content_scripts"][0]["js"],
        json!(["tuff-compat.js", "a.js"])
    );
    assert_eq!(
        m["content_security_policy"]["extension_pages"],
        "script-src 'self'; object-src 'self'"
    );
    assert_eq!(
        m["web_accessible_resources"][0]["resources"],
        json!(["i.png"])
    );
    assert_eq!(
        m["commands"]["_execute_action"]["suggested_key"]["default"],
        "Alt+Shift+O"
    );
    let read = |name: &str| fs::read_to_string(review.stage.path().join(name)).unwrap();
    assert_eq!(
        read("tuff-worker.js"),
        "importScripts(\"/tuff-compat.js\");\nimportScripts(\"/a.js\");\nimportScripts(\"/b.js\");\n"
    );
    assert_eq!(
        read("p.html"),
        r#"<!doctype html><script src="/tuff-compat.js"></script><script src='a.js'></script>"#
    );
    entry.set("siteAccess", &json!("none")).unwrap();
    entry.set("deniedPermissions", &json!(["storage"])).unwrap();
    let limited = entry.limited();
    assert_eq!(limited["permissions"], json!(["contextMenus"]));
    assert_eq!(limited["host_permissions"], json!([]));
    assert!(limited.get("content_scripts").is_none());
    assert!(limited.get("optional_permissions").is_none());
}

#[test]
fn firefox_dual_manifest_prefers_the_packaged_module_worker() {
    let root = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let m = json!({
        "manifest_version":3, "name":"Example", "version":"1",
        "browser_specific_settings":{"gecko":{"id":"example@example.org"}},
        "background":{"scripts":["page.js"], "service_worker":"src/app.js","type":"module"},
        "content_scripts":[{"matches":["https://example.org/*"],"js":["page.js"],"world":"MAIN"}]
    });
    save(&dir.path().join("manifest.json"), &m).unwrap();
    fs::create_dir(dir.path().join("src")).unwrap();
    fs::write(dir.path().join("src/app.js"), "").unwrap();
    fs::write(dir.path().join("page.js"), "").unwrap();
    let review = prepare(root.path(), dir.path());
    let converted = &review.entry.manifest;
    assert_eq!(
        converted["background"],
        json!({"service_worker":"src/tuff-worker.js","type":"module"})
    );
    assert_eq!(converted["content_scripts"], m["content_scripts"]);
    assert_eq!(
        fs::read_to_string(review.stage.path().join("src/tuff-worker.js")).unwrap(),
        "import \"/tuff-compat.js\";\nimport \"/src/app.js\";\n"
    );
}

#[test]
fn unsupported_conversions_fail_before_review() {
    let root = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    for (field, value) in [
        ("permissions", json!(["webRequestBlocking"])),
        ("permissions", json!(["debugger"])),
        ("optional_permissions", json!(["nativeMessaging"])),
        ("permissions", json!(["storage",{"unsupported":true}])),
        ("permissions", json!(["cookies"])),
        ("background", json!({"page":"bg.html"})),
        (
            "background",
            json!({"scripts":["https://example.org/script.js"]}),
        ),
        ("background", json!({"scripts":["../other.js"]})),
        ("background", json!({"scripts":["missing.js"]})),
        (
            "background",
            json!({"scripts":["manifest.json"],"persistent":true}),
        ),
        (
            "content_security_policy",
            json!("script-src 'self' 'unsafe-eval'"),
        ),
        (
            "browser_action",
            json!({"default_popup":"//example.org/popup.html"}),
        ),
        ("theme", json!({})),
    ] {
        let mut m = json!({"manifest_version":2,"name":"Unsupported", "version":"1"});
        m[field] = value;
        save(&dir.path().join("manifest.json"), &m).unwrap();
        assert!(
            Source::Local(dir.path().to_owned(), None)
                .prepare(root.path(), 140)
                .is_err(),
            "{m}"
        );
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 0);
    }
}
