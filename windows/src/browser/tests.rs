use super::*;

fn action(b: &mut Browser, cmd: &str, args: Value) {
    assert!(b.action(cmd, &args), "{cmd} {args}");
}

fn open(b: &mut Browser, name: &str) -> String {
    action(b, "open", json!({"url":format!("https://{name}.example/")}));
    b.selected().unwrap()
}

#[test]
fn installed_windows_reuse_the_app_profile_without_an_icon() {
    let id = guid();
    let app = json!({"id":id.to_lowercase(),"profileId":guid(),"name":"Example","url":"https://example.org/"});
    let mut b = Browser::for_profile(&app);
    action(&mut b, "open", app);
    assert_eq!(b.profile(), id);
    assert_eq!(b.all_tabs()[0]["profile"], id);
    assert_eq!(b.ui()["profiles"][0]["name"], "Example");
}

fn bottom() -> Browser {
    let mut b = Browser::new(false);
    action(
        &mut b,
        "configure",
        json!({"tabs":{"newTabPosition":"bottom"}}),
    );
    b
}

fn urls(b: &Browser) -> List {
    array(&b.ui()["tabs"])
        .iter()
        .map(|t| t["url"].as_str().unwrap_or("").to_owned())
        .collect()
}

#[test]
fn opener_links_stay_together_and_closing_returns_to_the_opener() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let second = open(&mut b, "b");
    action(
        &mut b,
        "configure",
        json!({"tabs":{"newTabPosition":"top"}}),
    );
    let c = open(&mut b, "c");
    for url in ["https://one/", "https://two/"] {
        action(
            &mut b,
            "open",
            json!({"opener":a,"background":true,"url":url}),
        );
    }
    assert_eq!(b.selected(), Some(c));
    assert_eq!(
        urls(&b),
        [
            "https://c.example/",
            "https://a.example/",
            "https://one/",
            "https://two/",
            "https://b.example/"
        ]
    );
    action(&mut b, "tab3", json!({}));
    action(&mut b, "closeTab", json!({}));
    assert_eq!(b.selected(), Some(a));
    action(&mut b, "tab9", json!({}));
    assert_eq!(b.selected(), Some(second));
}

#[test]
fn after_close_and_reopening_use_the_saved_position() {
    for policy in ["above", "below", "recent"] {
        let mut b = bottom();
        let a = open(&mut b, "a");
        let mid = open(&mut b, "b");
        let c = open(&mut b, "c");
        action(&mut b, "configure", json!({"tabs":{"afterClose":policy}}));
        action(&mut b, "select", json!({"id":a}));
        action(&mut b, "select", json!({"id":mid}));
        action(&mut b, "close", json!({"id":mid}));
        assert_eq!(b.selected(), Some(if policy == "below" { c } else { a }));
        let mut b = Browser::restore(b.snapshot(true, true));
        action(&mut b, "reopenTab", json!({}));
        assert_eq!(
            urls(&b),
            [
                "https://a.example/",
                "https://b.example/",
                "https://c.example/"
            ]
        );
        assert!(!b.action("reopenTab", &json!({})));
    }
}

#[test]
fn mac_snapshot_retains_unknown_fields_windows_and_one_copy_of_each_id() {
    let profile = "6F9619FF-8B86-D011-B42D-00C04FC964FF";
    let mail = guid();
    let page = guid();
    let child = guid();
    let folder = guid();
    let other = json!({"windowID":guid(),"windowPlacement":"1,2,3,4 max","spaces":[],"future":42});
    let raw = json!({
        "currentSpace":1,"sidebarVisible":false,
        "profiles":[{"id":profile,"name":"Me","icon":"person","sharedStore":true,
            "favorites":[{"id":mail,"url":"https://mail/inbox","title":"Mail","homeURL":"https://mail/","historyStored":true}]}],
        "spaces":[
            {"id":guid(),"name":"Home","profile":profile.to_lowercase(),"extra":"abc","tabs":[{"id":page,"url":"https://a/","lastActive":788918400.5}],
             "pinnedItems":[{"future":true,"folder":{"id":folder,"name":"Folder","color":"blue","open":false,"tabs":[],
                "items":[{"tab":{"id":child,"url":"https://b/","customData":{"a":1}}}]}}]},
            {"id":guid(),"name":"Work","profile":profile,"selected":mail,
                "tabs":[{"id":page.to_lowercase(),"url":"https://duplicate/"}]}],
        "windows":[other],"closedWindows":[other],"frame":[[0,0],[1200,800]],"windowPlacement":"x","prefs":{"example":7}
    });
    let mut b = Browser::restore(raw.clone());
    assert_eq!(b.all_tabs().len(), 3);
    assert_eq!(b.ui()["selected"], mail);
    assert_eq!(b.ui()["tabs"].as_array().unwrap().len(), 1);
    assert_eq!(b.ui()["tabs"][0]["title"], "Mail");
    action(&mut b, "space1", json!({}));
    assert_eq!(b.ui()["folders"][0]["open"], false);
    assert_eq!(b.ui()["tabs"][1]["folder"], folder);
    let out = b.snapshot(true, true);
    for k in [
        "frame",
        "windows",
        "closedWindows",
        "prefs",
        "windowPlacement",
        "sidebarVisible",
    ] {
        assert_eq!(out[k], raw[k]);
    }
    assert_eq!(out["profiles"][0]["sharedStore"], true);
    assert_eq!(out["profiles"][0]["favorites"][0]["historyStored"], true);
    let home = &out["spaces"][0];
    assert_eq!(home["extra"], "abc");
    assert_eq!(home["tabs"][0]["lastActive"], 788918400.5);
    assert_eq!(home["pinnedItems"][0]["future"], true);
    assert_eq!(home["pinnedItems"][0]["folder"]["tabs"], home["pinned"]);
    assert_eq!(home["pinned"][0]["customData"]["a"], 1);
    assert_eq!(home["pinned"][0]["homeURL"], "https://b/");
    assert_eq!(Browser::restore(out.clone()).snapshot(true, true), out);
}

#[test]
fn legacy_favorites_and_flat_lists_are_upgraded() {
    let b = Browser::restore(
        json!({"currentSpace":23,"favorites":[{"id":guid(),"url":"https://star/"}],
        "spaces":[{"id":guid(),"profile":guid(),"pinned":[{"id":guid(),"url":"https://pin/"}],
            "tabs":[{"id":guid(),"url":"https://open/"}],"selected":guid()}]}),
    );
    assert_eq!(urls(&b), ["https://star/", "https://pin/", "https://open/"]);
    assert_eq!(b.ui()["currentSpace"], 0);
    assert!(b.selected().is_none());
    assert_eq!(
        b.snapshot(true, true)["spaces"][0]["pinnedItems"][0]["tab"]["homeURL"],
        "https://pin/"
    );
}

#[test]
fn pinned_close_returns_home_but_remove_can_be_undone() {
    let mut b = bottom();
    let id = open(&mut b, "mail");
    action(&mut b, "pin", json!({}));
    action(&mut b, "rename", json!({"title":"  Mailbox "}));
    action(
        &mut b,
        "navigate",
        json!({"url":"https://mail.example/inbox"}),
    );
    action(&mut b, "update", json!({"title":"Inbox","favicon":"icon"}));
    action(&mut b, "close", json!({"id":id}));
    assert_eq!(b.ui()["tabs"][0]["customTitle"], "Mailbox");
    assert_eq!(b.ui()["tabs"][0]["pinned"], true);
    assert_eq!(urls(&b), ["https://mail.example/"]);
    assert!(b.selected().is_none());
    assert!(b.closed.is_empty());
    action(&mut b, "remove", json!({"id":id}));
    action(&mut b, "reopenTab", json!({}));
    assert_eq!(b.ui()["tabs"][0]["pinned"], false);
    assert_ne!(b.selected(), Some(id));
}

#[test]
fn nested_folders_cannot_form_a_cycle_and_deletion_can_be_undone() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let mid = open(&mut b, "b");
    let c = open(&mut b, "c");
    action(&mut b, "newFolder", json!({"tabs":[a,mid]}));
    let outer = b.ui()["folders"][0]["id"].clone();
    action(&mut b, "newFolder", json!({"parent":outer,"tabs":[c]}));
    let inner = b.ui()["folders"][1]["id"].clone();
    assert_eq!(b.ui()["folders"][1]["name"], "New Folder 2");
    assert!(!b.action("move", &json!({"id":outer,"folder":inner})));
    let mut b = Browser::restore(b.snapshot(true, true));
    assert_eq!(b.ui()["folders"][1]["parent"], outer);
    action(&mut b, "deleteFolder", json!({"id":outer}));
    assert!(b.all_tabs().is_empty());
    for name in ["a", "b", "c"] {
        action(&mut b, "reopenTab", json!({}));
        assert_eq!(b.ui()["tabs"][0]["url"], format!("https://{name}.example/"));
    }
}

#[test]
fn unified_area_preserves_pins_and_folders_without_saving_loose_tabs() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let mid = open(&mut b, "b");
    let c = open(&mut b, "c");
    let d = open(&mut b, "d");
    action(&mut b, "pin", json!({"id":a}));
    action(&mut b, "newFolder", json!({"tabs":[mid]}));
    action(&mut b, "configure", json!({"tabs":{"unifiedTabArea":true}}));
    action(&mut b, "newFolder", json!({"tabs":[c,d]}));
    action(&mut b, "takeOut", json!({"id":c}));
    action(
        &mut b,
        "open",
        json!({"opener":d,"url":"https://link/","background":true}),
    );
    let saved = b.snapshot(true, true);
    assert_eq!(
        saved["spaces"][0]["tabItems"][2]["folder"]["items"][1]["tab"]["url"],
        "https://link/"
    );
    assert_eq!(Browser::restore(saved.clone()).snapshot(true, true), saved);
    assert_eq!(
        b.snapshot(false, true)["spaces"][0]["tabItems"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    action(
        &mut b,
        "configure",
        json!({"tabs":{"unifiedTabArea":false}}),
    );
    assert_eq!(b.space().tabs, [c]);
    assert_eq!(b.space().pinned.len(), 3);
    assert!(b.tabs[&d].home.is_some());
}

#[test]
fn favorited_tab_belongs_to_the_profile_and_a_move_prunes_related_selections() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let second = open(&mut b, "b");
    action(&mut b, "favorite", json!({"id":a}));
    action(&mut b, "select", json!({"id":a}));
    action(&mut b, "newSpace", json!({"name":"Space 2"}));
    assert!(b.selected().is_none());
    action(&mut b, "select", json!({"id":a}));
    assert_eq!(b.all_tabs().len(), 2);
    action(&mut b, "pin", json!({"id":a}));
    assert_eq!(b.spaces[0].selected, Some(second));
    assert_eq!(b.selected(), Some(a));
}

#[test]
fn settings_space_and_profile_edits_keep_the_current_space() {
    let mut b = bottom();
    let first = b.profile();
    action(&mut b, "profiles.add", json!({"name":"Work"}));
    let work = b.profiles[1].id.clone();
    action(
        &mut b,
        "profiles.rename",
        json!({"id":work,"name":"Office"}),
    );
    action(
        &mut b,
        "spaces.add",
        json!({"profileId":work,"name":"Docs","color":"#010203"}),
    );
    assert_eq!(b.profile(), work);
    let s = b.space().id.clone();
    let tab = open(&mut b, "docs");
    action(
        &mut b,
        "spaces.update",
        json!({"id":s,"name":"Documents","icon":"book","index":0}),
    );
    assert_eq!(b.ui()["currentSpace"], 0);
    assert_eq!(b.ui()["spaces"][0]["colorHex"], "#010203");
    assert_eq!(b.all_tabs()[0]["profile"], work);
    assert!(!b.action("profiles.remove", &json!({"id":first})));
    assert_eq!(b.profiles.len(), 2);
    action(&mut b, "profiles.remove", json!({"id":work}));
    assert_eq!(b.profile(), first);
    assert_eq!(b.selected(), Some(tab));
    assert!(!b.action("profiles.remove", &json!({"id":first})));
    action(&mut b, "spaces.remove", json!({"id":s}));
    assert!(b.all_tabs().is_empty());
    assert!(!b.action("spaces.remove", &json!({"id":b.space().id})));
}

#[test]
fn split_panes_follow_their_tabs_and_keep_weights_when_swapped() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let second = open(&mut b, "b");
    let c = open(&mut b, "c");
    action(&mut b, "split", json!({"id":a}));
    action(&mut b, "split", json!({"id":second}));
    assert_eq!(b.ui()["split"], json!([c, a, second]));
    action(&mut b, "splitResize", json!({"weights":[1,2,1]}));
    action(&mut b, "splitSwap", json!({}));
    assert_eq!(b.ui()["weights"], json!([0.25, 0.5, 0.25]));
    let d = open(&mut b, "d");
    assert_eq!(b.ui()["split"], json!([]));
    let mut b = Browser::restore(b.snapshot(true, true));
    action(&mut b, "select", json!({"id":second}));
    action(&mut b, "close", json!({"id":c}));
    assert_eq!(b.ui()["split"], json!([second, a]));
    action(&mut b, "splitFocus", json!({}));
    assert_eq!(b.selected(), Some(a.clone()));
    action(&mut b, "splitLeave", json!({"id":a}));
    assert_eq!(b.selected(), Some(second.clone()));
    assert_eq!(b.ui()["split"], json!([]));
    action(&mut b, "splitPlace", json!({"id":d,"pane":0}));
    assert_eq!(b.ui()["split"], json!([d, second]));
    action(&mut b, "splitClose", json!({}));
    assert_eq!(b.selected(), Some(d));
}

#[test]
fn history_survives_restore_back_forward_a_copy_and_reopen() {
    let mut b = bottom();
    open(&mut b, "one");
    for url in ["https://two/", "https://three/"] {
        action(&mut b, "navigate", json!({"url":url}));
    }
    action(&mut b, "back", json!({}));
    let disk = b.snapshot(true, true);
    assert_eq!(
        disk["spaces"][0]["tabs"][0]["backForward"]["pages"][1]["url"],
        ""
    );
    let mut b = Browser::restore(disk);
    action(&mut b, "duplicate", json!({}));
    action(&mut b, "closeTab", json!({}));
    action(&mut b, "reopenTab", json!({}));
    action(&mut b, "forward", json!({}));
    assert_eq!(b.ui()["tabs"][1]["url"], "https://three/");
    action(&mut b, "back", json!({}));
    action(&mut b, "navigate", json!({"url":"https://four/"}));
    assert!(!b.action("forward", &json!({})));
    assert_eq!(b.ui()["tabs"][1]["url"], "https://four/");
}

#[test]
fn private_state_and_cleared_history_do_not_reach_the_disk() {
    let mut b = bottom();
    open(&mut b, "a");
    action(&mut b, "pin", json!({}));
    action(&mut b, "navigate", json!({"url":"https://away/"}));
    action(&mut b, "update", json!({"title":"Away"}));
    open(&mut b, "b");
    action(&mut b, "closeTab", json!({}));
    let mut file = b.snapshot(true, true);
    file["spaces"][0]["pinnedItems"][0]["tab"]["historyStored"] = json!(true);
    file["spaces"][0]["pinnedItems"][0]["tab"]["history"] = json!("encoded");
    file["windows"] = json!([file]);
    file["closedWindows"] = file["windows"].clone();
    let b = Browser::restore(file);
    let filtered = b.snapshot(true, false);
    for word in [
        "encoded",
        "historyStored",
        "backForward",
        "https://b.example/",
        "closedWindows",
    ] {
        assert!(!filtered.to_string().contains(word));
    }
    let pins = b.snapshot(false, true);
    assert_eq!(pins["spaces"][0]["pinned"][0]["title"], "");
    assert_eq!(pins["spaces"][0]["pinned"][0]["url"], "https://a.example/");
    assert!(pins.get("windows").is_none());
    let mut incognito = Browser::new(true);
    open(&mut incognito, "private");
    assert!(incognito.snapshot(true, true).is_null());
    assert!(incognito.sidebar(0).is_null());
}

#[test]
fn sidebar_round_trip_keeps_local_pages_and_a_bad_plan_is_atomic() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    action(&mut b, "pin", json!({"id":a}));
    action(
        &mut b,
        "navigate",
        json!({"url":"https://a.example/elsewhere"}),
    );
    let t = open(&mut b, "research");
    action(&mut b, "newFolder", json!({"name":"Reading","tabs":[t]}));
    open(&mut b, "normal");
    action(&mut b, "newTab", json!({}));
    let before = b.sidebar(0);
    assert_eq!(
        before["spaces"][0]["pinned"][0]["url"],
        "https://a.example/"
    );
    assert_eq!(array(&before["spaces"][0]["tabs"]).len(), 1);
    let mut plan = before.clone();
    plan["includesTabs"] = json!(true);
    plan["revision"] = json!(4);
    assert_eq!(b.apply_sync(&plan), 4);
    assert_eq!(b.sidebar(0), before);
    assert_eq!(b.tabs[&a].address(), "https://a.example/elsewhere");
    assert_eq!(b.all_tabs().len(), 4);
    plan["spaces"][0]["name"] = json!("Changed");
    plan["spaces"][0]["pinned"][1]["items"][0]["id"] = json!(a);
    assert_eq!(b.apply_sync(&plan), 4);
    assert_eq!(b.sidebar(0), before);
    plan["spaces"] = json!([]);
    plan["revision"] = json!(7);
    assert_eq!(b.apply_sync(&plan), 7);
    assert_eq!(b.sidebar(0), before);
}

#[test]
fn sync_preserves_concurrent_opens_and_promotions() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    let gone = open(&mut b, "gone");
    let pin = open(&mut b, "pin");
    let star = open(&mut b, "star");
    let before = b.sidebar(0);
    let mut plan = before.clone();
    plan["includesTabs"] = json!(true);
    plan["spaces"][0]["tabs"]
        .as_array_mut()
        .unwrap()
        .retain(|t| t["id"] == a || t["id"] == star);
    plan["before"] = before;
    let fresh = open(&mut b, "fresh");
    action(&mut b, "pin", json!({"id":pin}));
    action(&mut b, "favorite", json!({"id":star}));
    b.apply_sync(&plan);
    assert_eq!(b.space().pinned, [pin]);
    assert_eq!(b.profiles[0].favorites, [star]);
    assert_eq!(b.space().tabs, [fresh, a]);
    assert!(!b.tabs.contains_key(&gone));
    assert_eq!(b.all_tabs().len(), 4);
}

#[test]
fn sync_can_change_only_the_pinned_section() {
    let mut b = bottom();
    let pin = open(&mut b, "a");
    action(&mut b, "pin", json!({}));
    let other = open(&mut b, "b");
    action(&mut b, "select", json!({"id":pin}));
    let mut plan = b.sidebar(0);
    plan["spaces"][0]["pinned"] = json!([{"id":guid(),"url":"https://new/","title":"New"}]);
    plan["spaces"][0]["name"] = json!("Renamed");
    plan["spaces"][0]["tabs"] = json!([]);
    b.apply_sync(&plan);
    assert_eq!(b.space().name, "Renamed");
    assert!(b.selected().is_none());
    assert_eq!(b.space().tabs, [other]);
    assert_eq!(b.ui()["tabs"][0]["homeURL"], "https://new/");
}

#[test]
fn imports_keep_groups_and_target_the_requested_profile() {
    let mut b = bottom();
    action(&mut b, "profiles.add", json!({"name":"Office"}));
    let work = b.profiles[1].id.clone();
    let mut read = json!({
        "layout":{"favorites":[{"title":"Mail","url":"https://mail/"}],"spaces":[
            {"name":"Home","color":"#112233","pinned":[{"name":"Outer","items":[
                {"name":"Inner","items":[{"title":"Deep","url":"https://deep/"}]}]},{"url":"https://top/"}]}]},
        "open":{"pinned":[{"url":"https://pin/"}],"tabs":[{"url":"https://normal/"},{"url":"https://top/#duplicate"}],
            "groups":[{"name":"Group","isOpen":false,"color":"purple","tabs":[{"url":"https://first/"},{"url":"https://second/"}]}]}
    });
    assert!(b.import("missing", &read).is_none());
    let counts = b.import(&work, &read).unwrap();
    assert_eq!(
        counts,
        json!({"spaces":1,"favorites":1,"pinnedTabs":2,"openTabs":4,"tabGroups":1})
    );
    assert_eq!(b.current, 0);
    assert!(urls(&b).is_empty());
    read["layout"] = Value::Null;
    assert_eq!(b.import(&work, &read).unwrap()["openTabs"], 0);
    action(&mut b, "space2", json!({}));
    assert_eq!(b.space().name, "Home 2");
    assert_eq!(b.space().color_hex, "#112233");
    assert_eq!(b.ui()["folders"][2]["open"], false);
    assert_eq!(b.ui()["folders"][2]["color"], "purple");
    assert_eq!(
        urls(&b),
        [
            "https://mail/",
            "https://deep/",
            "https://top/",
            "https://pin/",
            "https://first/",
            "https://second/",
            "https://normal/"
        ]
    );
}

#[test]
fn archive_and_unload_skip_busy_pages_and_visible_panes() {
    let mut b = bottom();
    action(
        &mut b,
        "configure",
        json!({"tabs":{"closeIdleAfterHours":12},"general":{"sleepAfterMinutes":30}}),
    );
    let idle = open(&mut b, "idle");
    let busy = open(&mut b, "busy");
    let a = open(&mut b, "a");
    open(&mut b, "b");
    action(&mut b, "split", json!({"id":a}));
    action(&mut b, "update", json!({"id":busy,"usesMicrophone":true}));
    for t in b.tabs.values_mut() {
        t.last_active = now() - 13.0 * 3600.0;
    }
    assert_eq!(b.tabs_to_unload(), std::slice::from_ref(&idle));
    assert_eq!(b.tabs_to_archive(), std::slice::from_ref(&idle));
    action(&mut b, "newSpace", json!({}));
    assert_eq!(b.tabs_to_archive(), [idle]);
    action(&mut b, "archiveIdle", json!({}));
    assert!(b.closed.is_empty());
    assert_eq!(b.archived.len(), 1);
    let mut b = Browser::restore(b.snapshot(true, true));
    let entry = b.archived[0]["id"].clone();
    action(&mut b, "reopenArchived", json!({"id":entry}));
    assert_eq!(b.current, 0);
    assert_eq!(urls(&b)[0], "https://idle.example/");
    assert!(b.archived.is_empty());
}

#[test]
fn duplicate_checks_close_only_cleared_tabs_that_are_still_safe() {
    let mut b = bottom();
    let first = open(&mut b, "same");
    let edited = open(&mut b, "same");
    let last = open(&mut b, "same");
    assert_eq!(b.duplicate_tabs(), [first.clone(), edited.clone()]);
    action(&mut b, "select", json!({"id":first}));
    assert!(!b.action("closeDuplicates", &json!({"checked":[first]})));
    action(&mut b, "update", json!({"id":edited,"unsaved":true}));
    assert_eq!(b.duplicate_tabs(), std::slice::from_ref(&last));
    action(&mut b, "closeDuplicates", json!({"checked":[edited,last]}));
    assert_eq!(b.selected(), Some(first));
    assert!(b.tabs.contains_key(&edited));
    assert!(!b.tabs.contains_key(&last));
}

#[test]
fn duplicates_preserve_app_routes_playing_tabs_and_the_visible_one() {
    let mut b = bottom();
    open(&mut b, "same");
    let keep = open(&mut b, "same");
    action(
        &mut b,
        "update",
        json!({"url":"https://same.example/#heading"}),
    );
    open(&mut b, "same");
    action(
        &mut b,
        "update",
        json!({"url":"https://same.example/#/inbox"}),
    );
    open(&mut b, "same");
    action(&mut b, "update", json!({"playing":true}));
    action(&mut b, "select", json!({"id":keep}));
    action(&mut b, "closeDuplicates", json!({}));
    assert_eq!(b.selected(), Some(keep));
    assert_eq!(
        urls(&b),
        [
            "https://same.example/#heading",
            "https://same.example/#/inbox",
            "https://same.example/"
        ]
    );
}

#[test]
fn clearing_a_profile_also_clears_its_part_of_closed_windows() {
    let mut b = bottom();
    let home = b.profile();
    open(&mut b, "home");
    open(&mut b, "closed");
    action(&mut b, "closeTab", json!({}));
    action(&mut b, "profiles.add", json!({"name":"Office"}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "spaces.add", json!({"profileId":work}));
    open(&mut b, "work");
    open(&mut b, "archived");
    action(&mut b, "archive", json!({}));
    let mut saved = b.snapshot(true, true);
    saved["closedWindows"] = json!([saved]);
    let mut b = Browser::restore(saved);
    action(&mut b, "forgetClosed", json!({"profile":home}));
    assert_eq!(b.archived.len(), 1);
    assert!(b.closed.is_empty());
    let file = b.snapshot(true, true);
    assert_eq!(file["closedWindows"][0]["spaces"][0]["profile"], work);
    assert_eq!(array(&file["closedWindows"][0]["spaces"]).len(), 1);
    action(&mut b, "profiles.remove", json!({"id":work}));
    let file = b.snapshot(true, true);
    assert_eq!(file["closedWindows"][0]["spaces"][0]["profile"], home);
    assert_eq!(
        file["closedWindows"][0]["spaces"][0]["tabs"][0]["url"],
        "https://work.example/"
    );
    assert!(b.archived.is_empty());
}

#[test]
fn malformed_history_and_invalid_splits_do_not_discard_valid_tabs() {
    let mut b = bottom();
    let a = open(&mut b, "a");
    open(&mut b, "b");
    let mut saved = b.snapshot(true, true);
    let s = &mut saved["spaces"][0];
    s["tabs"][0]["backForward"] = json!({"index":20,"pages":[{"url":"https://old/"}]});
    s["split"] = json!({"tabs":[a,a],"weights":[0.5,0.5]});
    let b = Browser::restore(saved);
    assert!(b.tabs[&a].back_forward.is_none());
    assert!(b.space().split.is_none());
    assert_eq!(b.all_tabs().len(), 2);
}

#[test]
fn restored_history_discards_long_addresses_and_limits_the_list() {
    let mut b = bottom();
    open(&mut b, "docs");
    action(
        &mut b,
        "update",
        json!({"backForward":{"index":1,"pages":[
        {"url":"x".repeat(5000)},{"url":""},{"url":"https://next/"}]}}),
    );
    let h = b.snapshot(true, true)["spaces"][0]["tabs"][0]["backForward"].clone();
    assert_eq!(h["index"], 0);
    assert_eq!(array(&h["pages"]).len(), 2);
    for i in 0..52 {
        action(
            &mut b,
            "navigate",
            json!({"url":format!("https://docs/{i}")}),
        );
    }
    let h = b.snapshot(true, true)["spaces"][0]["tabs"][0]["backForward"].clone();
    assert_eq!(h["index"], 49);
    assert_eq!(array(&h["pages"]).len(), 50);
}

#[test]
fn a_group_moves_between_windows_without_recording_a_close() {
    let mut from = bottom();
    let a = open(&mut from, "a");
    let pinned = open(&mut from, "b");
    action(&mut from, "pin", json!({}));
    let c = open(&mut from, "c");
    let mut to = bottom();
    let there = open(&mut to, "there");
    let group = [pinned.clone(), c.clone()];
    assert!(to.receive(&mut from, &group, &json!({"index":0})));
    assert_eq!(to.space().tabs, [pinned.clone(), c, there]);
    assert_eq!(to.selected(), Some(pinned.clone()));
    assert!(to.tabs[&pinned].home.is_none());
    assert!(from.closed().is_empty());
    assert_eq!(from.space().tabs, [a]);
    assert!(!Browser::new(true).receive(&mut to, &group, &json!({})));
}

#[test]
fn reopening_windows_matches_current_profiles_and_remembers_placement() {
    let mut main = bottom();
    let mut other = main.clone();
    let window_id = guid();
    other.window.insert("windowID".into(), json!(window_id));
    other
        .window
        .insert("windowPlacement".into(), json!("10,20,800,600"));
    open(&mut other, "other");
    assert!(main.remember_window(&other));
    action(
        &mut main,
        "profiles.rename",
        json!({"id":other.profile(),"name":"New Name"}),
    );
    let mut disk = main.snapshot(true, true);
    disk["windows"] = json!([other.snapshot(true, true)]);
    let mut main = Browser::restore(disk);
    let opening = main.take_windows();
    assert_eq!(opening.len(), 1);
    assert_eq!(opening[0].profiles[0].name, "New Name");
    assert!(main.take_windows().is_empty());
    let again = main.reopen_window().unwrap();
    assert_eq!(again.window["windowID"], window_id);
    assert_eq!(again.window["windowPlacement"], "10,20,800,600");
    assert_eq!(again.profiles[0].name, "New Name");
    assert_eq!(urls(&again), ["https://other.example/"]);
    assert!(main.reopen_window().is_none());
}

#[test]
fn multi_selection_moves_in_sidebar_order_and_closes_together() {
    let mut b = bottom();
    let all: List = ["a", "b", "c", "d", "e", "f"]
        .iter()
        .map(|v| open(&mut b, v))
        .collect();
    action(&mut b, "select", json!({"id":all[1]}));
    action(&mut b, "select", json!({"id":all[3],"shift":true}));
    assert_eq!(b.together(&all[2]), all[1..=3]);
    action(&mut b, "select", json!({"id":all[2],"ctrl":true}));
    action(&mut b, "move", json!({"id":all[1],"before":all[5]}));
    assert_eq!(b.space().tabs, [0, 2, 4, 1, 3, 5].map(|i| all[i].clone()));
    action(&mut b, "select", json!({"id":all[3],"ctrl":true}));
    action(&mut b, "closeTab", json!({}));
    assert_eq!(b.space().tabs, [0, 2, 4, 5].map(|i| all[i].clone()));
    assert_eq!(b.selected(), Some(all[5].clone()));
}

#[test]
fn stale_ids_do_not_act_on_the_current_page() {
    let mut b = Browser::default();
    let a = open(&mut b, "a");
    let stale = guid();
    for command in [
        "select",
        "navigate",
        "close",
        "pin",
        "move",
        "split",
        "mute",
        "update",
        "duplicate",
    ] {
        assert!(!b.action(command, &json!({"id":stale,"url":"https://other/"})));
    }
    assert_eq!(b.selected(), Some(a.clone()));
    action(&mut b, "split", json!({"url":"https://other/"}));
    assert_eq!(b.ui()["split"][0], a);
    assert_eq!(b.visible().len(), 2);
}

#[test]
fn background_space_changes_and_split_limits_never_leave_unavailable_panes() {
    let mut b = bottom();
    let tabs: List = ["a", "b", "c", "d", "e", "f"]
        .iter()
        .map(|v| open(&mut b, v))
        .collect();
    for id in &tabs[..5] {
        action(&mut b, "split", json!({"id":id}));
    }
    assert_eq!(b.visible().len(), 4);
    assert_eq!(b.selected(), Some(tabs[4].clone()));
    action(&mut b, "newSpace", json!({"name":"Other"}));
    let second = b.space().id.clone();
    action(&mut b, "space1", json!({}));
    action(&mut b, "move", json!({"id":tabs[4],"space":second}));
    assert!(b.visible().iter().all(|id| b.order(b.current).contains(id)));
    assert_eq!(b.spaces[0].split.as_ref().unwrap().tabs.len(), 3);
    action(&mut b, "select", json!({"id":tabs[4]}));
    assert_eq!(b.space().id, second);
}

#[test]
fn a_recreated_view_keeps_both_sides_until_a_new_link_is_opened() {
    fn update(b: &mut Browser, at: usize, pages: &[(i64, &str)]) {
        let entries: Vec<_> = pages
            .iter()
            .map(|(id, url)| json!({"id":id,"url":url,"title":url}))
            .collect();
        action(
            b,
            "update",
            json!({"liveHistory":{"currentIndex":at,"entries":entries}}),
        );
    }
    let mut b = bottom();
    let id = open(&mut b, "start");
    update(&mut b, 1, &[(1, "a"), (2, "b"), (3, "c")]);
    assert_eq!(b.adjacent_entry(&id, true), Some(1));
    assert_eq!(b.adjacent_entry(&id, false), Some(3));
    action(&mut b, "sleep", json!({}));
    assert_eq!(b.adjacent_entry(&id, true), None);
    update(&mut b, 0, &[(1, "about:blank")]);
    assert_eq!(b.tabs[&id].address(), "b");
    update(&mut b, 0, &[(7, "b")]);
    update(&mut b, 0, &[(8, "redirect")]);
    assert_eq!(b.tabs[&id].directions(), (true, true));
    update(&mut b, 1, &[(8, "redirect"), (9, "d")]);
    assert_eq!(b.tabs[&id].directions(), (true, false));
    update(&mut b, 0, &[(8, "redirect"), (9, "d")]);
    assert_eq!(b.adjacent_entry(&id, true), None);
    assert_eq!(b.adjacent_entry(&id, false), Some(9));
    let saved = b.snapshot(true, true);
    let history = &saved["spaces"][0]["tabs"][0]["backForward"];
    assert_eq!(history["index"], 1);
    assert_eq!(history["pages"][0]["url"], "a");
    assert_eq!(history["pages"][2]["url"], "d");
    assert!(history["pages"][2].get("id").is_none());
    action(&mut b, "back", json!({}));
    assert_eq!(b.tabs[&id].address(), "a");
    update(&mut b, 0, &[(10, "a"), (11, "new")]);
    assert_eq!(b.tabs[&id].directions(), (false, true));
    action(&mut b, "forward", json!({}));
    assert_eq!(b.tabs[&id].address(), "new");
}

#[test]
fn navigation_already_in_a_live_view_is_counted_once() {
    let mut b = bottom();
    open(&mut b, "a");
    action(&mut b, "navigate", json!({"url":"https://b/"}));
    action(
        &mut b,
        "update",
        json!({"liveHistory":{"currentIndex":1,"entries":[
            {"id":1,"url":"https://a.example/"},{"id":2,"url":"https://b/"}
        ]}}),
    );
    action(&mut b, "back", json!({}));
    assert_eq!(urls(&b), ["https://a.example/"]);
    assert!(!b.action("back", &json!({})));
}

#[test]
fn closed_and_archived_lists_have_separate_limits_and_retention() {
    let mut b = bottom();
    for n in 0..55 {
        open(&mut b, &format!("t{n}"));
        action(&mut b, "closeTab", json!({}));
    }
    assert_eq!(b.closed().len(), 50);
    assert_eq!(b.closed()[0]["url"], "https://t5.example/");
    open(&mut b, "old");
    action(&mut b, "archive", json!({}));
    b.archived[0]["archivedAt"] = json!(now() - 31.0 * 86400.0);
    open(&mut b, "new");
    action(&mut b, "archive", json!({}));
    assert_eq!(b.archived().len(), 1);
    assert_eq!(b.archived()[0]["url"], "https://new.example/");
    assert_eq!(b.closed().len(), 50);
}

#[test]
fn closing_uses_only_the_tabs_checked_before_confirmation() {
    let mut b = bottom();
    let first = open(&mut b, "first");
    let second = open(&mut b, "second");
    let active = open(&mut b, "active");
    for id in [&first, &second, &active] {
        action(&mut b, "select", json!({"id":id,"ctrl":true}));
    }
    let checked = b.close_targets("closeTab", None);
    assert_eq!(checked, [first.clone(), second.clone()]);
    assert_eq!(b.close_targets("remove", Some(&second)), checked);
    assert_eq!(
        b.close_targets("close", Some(&active)),
        std::slice::from_ref(&active)
    );
    action(&mut b, "select", json!({"id":active,"ctrl":true}));
    assert!(b.close_tabs(&checked, false, true));
    assert_eq!(b.space().tabs, [active]);
}

#[test]
fn unified_pins_survive_idle_and_duplicate_cleanup() {
    let mut b = bottom();
    let pin = open(&mut b, "same");
    let nested = open(&mut b, "same");
    action(&mut b, "pin", json!({"id":pin}));
    action(&mut b, "newFolder", json!({"tabs":[nested]}));
    action(
        &mut b,
        "configure",
        json!({"tabs":{"unifiedTabArea":true,"closeIdleAfterHours":12}}),
    );
    let ordinary = open(&mut b, "other");
    open(&mut b, "same");
    for t in b.tabs.values_mut() {
        t.last_active = now() - 86400.;
    }
    assert_eq!(b.tabs_to_archive(), [ordinary]);
    assert!(!b.action("archive", &json!({"id":pin})));
    assert!(b.duplicate_tabs().is_empty());
    action(&mut b, "archiveIdle", json!({}));
    assert!(b.tabs.contains_key(&pin) && b.tabs.contains_key(&nested));
}

#[test]
fn moving_a_space_from_settings_keeps_its_own_profile() {
    let mut b = bottom();
    let home = b.space().id.clone();
    let personal = b.profile();
    action(&mut b, "profiles.add", json!({"name":"Work"}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "spaces.add", json!({"profileId":work}));
    let docs = b.space().id.clone();
    let tab = open(&mut b, "docs");
    action(&mut b, "space", json!({"id":home}));
    action(
        &mut b,
        "spaces.update",
        json!({"id":docs,"index":0,"profile":personal}),
    );
    assert_eq!(b.spaces[0].profile, work);
    assert!(b.tabs[&tab].page.awake);
    assert_eq!(b.space().id, home);
    action(
        &mut b,
        "spaces.update",
        json!({"id":docs,"profileId":personal,"profile":personal}),
    );
    assert_eq!(b.spaces[0].profile, personal);
    assert!(!b.tabs[&tab].page.awake);
}

#[test]
fn settings_reuses_only_a_tab_in_the_current_space() {
    let mut b = bottom();
    action(&mut b, "open", json!({"url":"tuff://settings#privacy"}));
    let personal = b.selected();
    action(&mut b, "profiles.add", json!({"name":"Work"}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "spaces.add", json!({"profileId":work}));
    assert!(b.settings_tab().is_none());
    action(&mut b, "open", json!({"url":"tuff://settings#spaces"}));
    assert_eq!(b.settings_tab(), b.selected());
    action(&mut b, "previousSpace", json!({}));
    assert_eq!(b.settings_tab(), personal);
}

#[test]
fn traversing_restored_history_starts_a_fresh_view_without_losing_forward() {
    let mut b = bottom();
    let id = open(&mut b, "one");
    action(&mut b, "navigate", json!({"url":"https://two.example/"}));
    action(&mut b, "navigate", json!({"url":"https://three.example/"}));
    let mut b = Browser::restore(b.snapshot(true, true));
    for (entry, host) in [(1, "three"), (2, "two"), (3, "one")] {
        if entry > 1 {
            assert_eq!(b.adjacent_entry(&id, true), None);
            action(&mut b, "back", json!({}));
            assert!(!b.tabs[&id].page.playing);
            assert!(!b.tabs[&id].page.awake);
            assert!(b.tabs[&id].page.muted);
        }
        let url = format!("https://{host}.example/");
        assert_eq!(b.tabs[&id].address(), url);
        action(
            &mut b,
            "update",
            json!({"playing":true,"muted":true,"awake":true,
            "liveHistory":{"currentIndex":0,"entries":[{"id":entry,"url":url}]}}),
        );
    }
    for host in ["two", "three"] {
        action(&mut b, "forward", json!({}));
        assert_eq!(b.tabs[&id].address(), format!("https://{host}.example/"));
    }
    assert!(!b.action("forward", &json!({})));
}

#[test]
fn closed_and_archived_tabs_reopen_with_their_original_profile() {
    let mut b = bottom();
    let personal = b.profile();
    let home = b.space().id.clone();
    open(&mut b, "one");
    action(&mut b, "navigate", json!({"url":"https://two.example/"}));
    action(&mut b, "close", json!({}));
    open(&mut b, "three");
    action(&mut b, "archive", json!({}));
    let mut saved = b.snapshot(true, true);
    // Legacy sessions only identify the space.
    saved["archivedTabs"][0]
        .as_object_mut()
        .unwrap()
        .remove("profileID");
    let mut b = Browser::restore(saved);
    assert_eq!(b.archived()[0]["profileID"], personal);
    action(&mut b, "profiles.add", json!({"name":"Work"}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "setProfile", json!({"id":work}));
    action(&mut b, "reopenTab", json!({}));
    assert_eq!(b.profile(), personal);
    assert_ne!(b.space().id, home);
    assert_eq!(b.space().name, "Personal");
    action(&mut b, "back", json!({}));
    assert_eq!(urls(&b), ["https://one.example/"]);
    action(&mut b, "space", json!({"id":home}));
    action(&mut b, "reopenArchived", json!({}));
    assert_eq!(b.profile(), personal);
    assert_eq!(b.spaces.len(), 2);
    assert!(b.spaces[0].tabs.is_empty());
}

#[test]
fn expired_archive_entries_are_pruned_even_if_idle_closing_is_off() {
    let mut b = bottom();
    for name in ["old", "recent"] {
        open(&mut b, name);
        action(&mut b, "archive", json!({}));
    }
    b.archived[0]["archivedAt"] = json!(now() - 31.0 * 86400.0);
    let mut b = Browser::restore(b.snapshot(true, true));
    assert_eq!(b.archived.len(), 1);
    assert_eq!(b.archived[0]["url"], "https://recent.example/");
    b.archived[0]["archivedAt"] = json!(now() - 31.0 * 86400.0);
    assert!(b.expire_archive());
    assert!(b.archived.is_empty());
}

#[test]
fn sync_keeps_folders_created_after_the_snapshot() {
    let mut b = bottom();
    action(&mut b, "newFolder", json!({"name":"Reading"}));
    let parent = b.space().pinned[0].clone();
    let promoted = open(&mut b, "article");
    let mut plan = b.sidebar(0);
    plan["before"] = plan.clone();
    plan["includesTabs"] = json!(true);
    plan["spaces"][0]["name"] = json!("Renamed elsewhere");
    action(
        &mut b,
        "newFolder",
        json!({"name":"Today","parent":parent,"tabs":[promoted]}),
    );
    action(&mut b, "newFolder", json!({"name":"Later"}));
    let pins = b.sidebar(0)["spaces"][0]["pinned"].clone();
    b.apply_sync(&plan);
    assert_eq!(b.space().name, "Renamed elsewhere");
    assert_eq!(b.sidebar(0)["spaces"][0]["pinned"], pins);
    assert_eq!(b.all_tabs().len(), 1);
    assert_eq!(b.selected(), Some(promoted));
}

#[test]
fn sync_keeps_a_new_local_space_with_its_profile_and_tabs() {
    let mut b = bottom();
    let first = open(&mut b, "first");
    action(&mut b, "newSpace", json!({}));
    let last = open(&mut b, "last");
    action(&mut b, "previousSpace", json!({}));
    let mut plan = b.sidebar(0);
    plan["before"] = plan.clone();
    plan["spaces"][0]["name"] = json!("Synced");
    plan["includesTabs"] = json!(true);
    action(&mut b, "newProfile", json!({"name":"Work"}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "newSpace", json!({"name":"Docs","profileId":work}));
    let pin = open(&mut b, "pin");
    action(&mut b, "pin", json!({}));
    let selected = open(&mut b, "selected");
    b.apply_sync(&plan);
    assert_eq!(b.spaces[0].name, "Synced");
    assert_eq!(b.spaces[0].tabs, [first]);
    assert_eq!(b.spaces[2].tabs, [last]);
    assert_eq!(b.current, 1);
    assert_eq!(b.space().name, "Docs");
    assert_eq!(b.profile(), work);
    assert_eq!(b.space().pinned, [pin]);
    assert_eq!(b.selected(), Some(selected));
}

#[test]
fn secondary_windows_keep_local_profiles_and_favourites_on_restore() {
    let mut main = bottom();
    let mut other = Browser::for_profile(&json!({"id":main.profile()}));
    action(&mut other, "newProfile", json!({"name":"Work"}));
    let work = other.profiles[1].id.clone();
    action(&mut other, "newSpace", json!({"profileId":work}));
    let mail = open(&mut other, "mail");
    action(&mut other, "favorite", json!({}));
    assert!(main.remember_window(&other));
    let mut saved = main.snapshot(true, true);
    saved["windows"] = json!([other.snapshot(true, true)]);
    let mut main = Browser::restore(saved);
    for window in [main.take_windows().remove(0), main.reopen_window().unwrap()] {
        assert_eq!(window.profile(), work);
        assert_eq!(window.selected().as_ref(), Some(&mail));
        assert_eq!(window.profiles[1].favorites, std::slice::from_ref(&mail));
    }
}

#[test]
fn parking_a_window_forgets_live_players_and_webview_history_ids() {
    let mut b = bottom();
    let id = open(&mut b, "two");
    action(
        &mut b,
        "update",
        json!({"playing":true,"loading":true,"liveHistory":{
            "currentIndex":1,"entries":[{"id":7,"url":"https://one.example/"},{"id":8,"url":"https://two.example/"}]
        }}),
    );
    assert_eq!(b.adjacent_entry(&id, true), Some(7));
    b.park(Some("20,40,800,600".into()));
    assert_eq!(b.adjacent_entry(&id, true), None);
    assert!(!b.tabs[&id].page.busy());
    assert!(!b.tabs[&id].page.awake);
    assert_eq!(b.snapshot(true, true)["windowPlacement"], "20,40,800,600");
    action(&mut b, "back", json!({}));
    assert_eq!(urls(&b), ["https://one.example/"]);
}

#[test]
fn new_tab_page_follows_the_active_layout_and_reuses_a_blank_tab() {
    for private in [false, true] {
        let mut b = Browser::new(private);
        let original = open(&mut b, "original");
        let mut prefs = json!({"tabs":{"layout":"horizontal","incognitoLayout":"vertical",
            "newTabPageHorizontal":true,"newTabPageVertical":false}});
        action(&mut b, "configure", prefs.clone());
        assert_eq!(b.action("prepareNewTab", &Value::Null), !private);
        if private {
            assert_eq!(b.selected(), Some(original));
            prefs["tabs"]["newTabPageVertical"] = json!(true);
            action(&mut b, "configure", prefs);
            action(&mut b, "prepareNewTab", Value::Null);
        }
        assert!(!b.action("prepareNewTab", &Value::Null));
        assert_eq!(b.tabs.len(), 2);
        assert_eq!(
            b.snapshot(true, true)["spaces"][0]["tabs"]
                .as_array()
                .map(Vec::len),
            (!private).then_some(1)
        );
        action(&mut b, "navigate", json!({"url":"https://typed.example/"}));
        assert_eq!(b.tabs.len(), 2);
        assert_eq!(
            b.tabs[&b.selected().unwrap()].address(),
            "https://typed.example/"
        );
    }
}

#[test]
fn damaged_display_fields_do_not_drop_profiles_spaces_or_nested_tabs() {
    let profile = guid();
    let saved = json!({
        "profiles":[{"id":profile,"icon":null,"favorites":[{"url":"https://mail/","title":null}]}],
        "spaces":[{"profile":profile,"name":"Home","colorHex":123,"selected":false,
            "pinnedItems":[{"folder":{"name":null,"open":1,"tabs":[
                {"url":"https://docs/","customTitle":false,"favicon":{}}
            ]}}],
            "tabs":[{"url":"https://news/","title":[]}]
        }]
    });
    let b = Browser::restore(saved);
    assert_eq!(b.profile(), profile);
    assert_eq!(b.folders.len(), 1);
    assert_eq!(
        urls(&b),
        ["https://mail/", "https://docs/", "https://news/"]
    );
    assert_eq!(urls(&Browser::restore(b.snapshot(true, true))), urls(&b));
}

#[test]
fn a_lost_renderer_cannot_leave_a_busy_tab_or_lend_ids_to_the_next_view() {
    let mut b = bottom();
    let id = open(&mut b, "two");
    action(
        &mut b,
        "update",
        json!({"playing":true,"muted":true,"loading":true,
        "liveHistory":{"currentIndex":1,"entries":[{"id":1,"url":"https://one/"},{"id":2,"url":"https://two/"}]}}),
    );
    action(&mut b, "sleep", json!({}));
    assert!(!b.tabs[&id].page.busy());
    assert!(b.tabs[&id].page.muted);
    assert!(b.adjacent_entry(&id, true).is_none());
    action(
        &mut b,
        "update",
        json!({"liveHistory":{"currentIndex":0,"entries":[{"id":1,"url":"https://two/"}]}}),
    );
    action(&mut b, "back", json!({}));
    assert_eq!(urls(&b), ["https://one/"]);
}

#[test]
fn layout_changes_keep_edited_files_in_their_original_profile() {
    let mut b = bottom();
    let edited = open(&mut b, "draft");
    let original = b.space().id.clone();
    action(&mut b, "newProfile", json!({}));
    let work = b.profiles[1].id.clone();
    action(&mut b, "newSpace", json!({"profileId":work}));
    let other = b.space().id.clone();
    let dirty = || std::iter::once(edited.as_str());
    for (cmd, args) in [
        ("spaces.remove", json!({"id":original})),
        ("spaces.update", json!({"id":original,"profileId":work})),
        ("move", json!({"id":edited,"space":other})),
    ] {
        assert!(b.change_layout(cmd, &args, dirty()).is_err());
        assert_eq!(b.spaces.len(), 2);
        assert_eq!(b.all_tabs()[0]["space"], original);
        assert_ne!(b.all_tabs()[0]["profile"], work);
    }
    b.change_layout("spaces.remove", &json!({"id":other}), dirty())
        .unwrap();
    assert!(
        b.change_layout("setProfile", &json!({"id":work}), dirty())
            .is_err()
    );
    b.change_layout("newFolder", &json!({"tabs":[edited]}), dirty())
        .unwrap();
    let folder = b.ui()["folders"][0]["id"].clone();
    assert!(
        b.change_layout("deleteFolder", &json!({"id":folder}), dirty())
            .is_err()
    );
    assert!(b.tabs.contains_key(&edited));
    b.change_layout("deleteFolder", &json!({"id":folder}), std::iter::empty())
        .unwrap();
    assert!(!b.tabs.contains_key(&edited));
}

#[test]
fn same_document_replacement_and_traversal_preserve_restored_history() {
    let mut b = bottom();
    let id = open(&mut b, "previous");
    action(&mut b, "navigate", json!({"url":"https://app/"}));
    let mut b = Browser::restore(b.snapshot(true, true));
    let mut change = |at: usize, entries: Value| {
        action(&mut b, "update", json!({"url":entries[at]["url"]}));
        action(
            &mut b,
            "update",
            json!({"liveHistory":{"currentIndex":at,"entries":entries}}),
        );
    };
    change(0, json!([{"id":1,"url":"https://app/"}]));
    change(0, json!([{"id":1,"url":"https://app/replace"}]));
    let entries = json!([{"id":1,"url":"https://app/replace"},{"id":2,"url":"https://app/push"}]);
    change(1, entries.clone());
    change(0, entries);
    assert_eq!(b.adjacent_entry(&id, false), Some(2));
    let mut b = Browser::restore(b.snapshot(true, true));
    action(&mut b, "back", json!({}));
    assert_eq!(b.tabs[&id].address(), "https://previous.example/");
    action(&mut b, "forward", json!({}));
    assert_eq!(b.tabs[&id].address(), "https://app/replace");
    action(&mut b, "forward", json!({}));
    assert_eq!(b.tabs[&id].address(), "https://app/push");
}
