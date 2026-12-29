use super::*;
use std::cell::RefCell;

const ID: &str = "FD53BB86-85BC-4786-A09B-988B1B221AA1";

impl Profile<'_> {
    fn answer(&self, settings: &Value, archived: &[Value], message: &Value) -> Reply {
        Request::new(self.id.into(), settings, archived, message.clone()).run(self.ask)
    }
}

#[test]
fn trusted_pages_are_self_contained_and_nonce_bound() {
    let prefs = json!({"theme":{"tintHex":"</style><script>bad()"},"windowsShortcuts":{"bookmark":"Ctrl+Shift+B"}});
    assert_eq!(html("../bookmarks", &prefs), None);
    assert_eq!(html("settings", &prefs), None);
    for name in ["history", "downloads", "bookmarks"] {
        let page = html(name, &prefs).unwrap();
        assert!(page.encode_utf16().count() * 2 < 2 * 1024 * 1024);
        let nonce = page
            .split_once("script-src 'nonce-")
            .unwrap()
            .1
            .split_once('\'')
            .unwrap()
            .0;
        assert_eq!(page.matches("<script").count(), 1);
        assert!(page.contains(&format!("<script nonce=\"{nonce}\">")));
        assert!(page.contains("default-src 'none'"));
        assert!(page.contains("web.postMessage({id, body})"));
        assert!(page.contains("window !== top"));
        assert!(page.contains("about:blank"));
        for forbidden in [
            "bad()",
            "sessionStorage",
            "__ACCENT__",
            "__KEYS__",
            "Finder",
            "⌘",
            "e.metaKey",
            "-apple-system",
        ] {
            assert!(
                !page.contains(forbidden),
                "{name} still contains {forbidden}"
            );
        }
        if name == "bookmarks" {
            assert!(page.contains("Ctrl+Shift+B"));
            assert!(page.contains("editBookmark(b)"));
            assert!(page.contains("editBookmark(null,"));
        }
    }
}

#[test]
fn history_list_and_overview_translate_between_seconds_and_milliseconds() {
    let prefs = json!({"privacy":{"saveHistory":false}});
    let profile = Profile {
        id: ID,
        ask: &|method, params| {
            assert_eq!(params["profile"], ID);
            match method {
                "history.browse" => {
                    assert_eq!(params["limit"], 500);
                    assert_eq!(params["offset"], 12);
                    assert_eq!(params["start"], 4.25);
                    assert_eq!(params["host"], "example.org");
                    assert!(params.get("end").is_none());
                    Ok(
                        json!({"items":[{"url":"https://WWW.Example.org/a","time":10.25}],"total":21}),
                    )
                }
                "history.overview" => {
                    assert_eq!(
                        params["ranges"],
                        json!([{"name":"today","start":1.5,"end":3.0}])
                    );
                    assert_eq!(params["sites"], 200);
                    Ok(json!({"total":21,"counts":{"today":2},"sites":[]}))
                }
                _ => panic!("unexpected request {method}"),
            }
        },
    };
    let result = profile
        .answer(
            &prefs,
            &[],
            &json!({"id":5,"body":{"cmd":"history.list","start":4250,
        "profile":"other","host":"EXAMPLE.ORG","limit":900,"offset":12}}),
        )
        .unwrap();
    assert_eq!(result["items"][0]["time"], 10250.0);
    assert_eq!(result["items"][0]["iconHost"], "www.example.org");
    assert_eq!(result["saving"], false);
    let overview = profile.answer(&prefs,&[
        json!({"profileID":ID,"url":"https://example.org"}),
        json!({"profileID":"another","url":"https://example.org"}),
    ],&json!({"cmd":"history.overview","sites":600,"ranges":{"today":[1500,3000],"invalid":[2]}})).unwrap();
    assert_eq!(overview["archived"], 1);
    assert_eq!(overview["counts"]["today"], 2);
    assert_eq!(overview["saving"], false);
}

#[test]
fn archives_use_the_session_epoch_and_only_the_current_profile() {
    let profile = Profile {
        id: ID,
        ask: &|_, _| panic!("archives are local"),
    };
    let archived = [
        json!({"profileID":ID,"id":"a","title":"Read this","archivedAt":0,"url":"https://www.example.org/"}),
        json!({"profileID":ID,"id":"b","title":"Ignored","archivedAt":0,"url":"https://ignored.org"}),
        json!({"profileID":ID.to_lowercase(),"id":"c","archivedAt":13.25,"url":"https://READ.example.org"}),
        json!({"profileID":"another","id":"d","title":"Read","archivedAt":0,"url":"https://private.org"}),
    ];
    let out = profile
        .answer(
            &Value::Null,
            &archived,
            &json!({"cmd":"history.archived","query":"READ"}),
        )
        .unwrap();
    assert_eq!(out["total"], 2);
    assert_eq!(out["items"][0]["id"], "c");
    assert_eq!(out["items"][0]["time"], 978307213250_i64);
    assert_eq!(out["items"][1]["host"], "example.org");
    assert_eq!(out["items"][1]["iconHost"], "www.example.org");
}

#[test]
fn range_deletions_use_seconds_but_individual_visits_use_milliseconds() {
    let calls = RefCell::new(vec![]);
    let profile = Profile {
        id: ID,
        ask: &|method, p| {
            calls.borrow_mut().push((method.to_owned(), p));
            Ok(Value::Null)
        },
    };
    let delete = |body| profile.answer(&Value::Null, &[], &body).unwrap();
    assert_eq!(
        delete(json!({"cmd":"history.deleteRange","start":1000,"end":2500})),
        true
    );
    assert_eq!(
        delete(json!({"cmd":"history.delete","urls":["a","b"],"times":[1000,2500]})),
        true
    );
    assert_eq!(
        delete(json!({"cmd":"history.delete","urls":["a","b"],"times":[2500]})),
        false
    );
    assert_eq!(
        delete(json!({"cmd":"history.deleteRange","start":1000})),
        false
    );
    assert_eq!(
        *calls.borrow(),
        vec![
            (
                "history.deleteRange".to_owned(),
                json!({"profile":ID,"start":1.0,"end":2.5})
            ),
            (
                "history.deleteVisit".to_owned(),
                json!({"profile":ID,"url":"a","time":1000})
            ),
            (
                "history.deleteVisit".to_owned(),
                json!({"profile":ID,"url":"b","time":2500})
            ),
        ]
    );
}

#[test]
fn reject_out_of_scope_requests_before_they_reach_swift() {
    let profile = Profile {
        id: "",
        ask: &|_, _| panic!("must not reach Swift"),
    };
    for cmd in [
        "history.clear",
        "history.deleteRange",
        "history.record",
        "passwords.list",
        "bm.open",
        "bookmarks.remove",
        "dl.clear",
    ] {
        assert!(
            profile
                .answer(&Value::Null, &[], &json!({"cmd":cmd,"profile":ID}))
                .is_err()
        );
    }
}

#[test]
fn bookmark_tree_supports_nested_folders_and_separators() {
    let profile = Profile {
        id: ID,
        ask: &|method, p| {
            assert_eq!(method, "bookmarks.list");
            assert_eq!(p, json!({"profile":ID}));
            Ok(json!([{"id":"f","title":"Folder","children":[
                {"id":"a","url":"https://www.example.org/","title":"Test","added":2.75},
                {"id":"b","separator":true},
                {"id":"c","url":"javascript:alert(1)"},
                {"id":"d","children":[]}
            ]}]))
        },
    };
    let tree = profile
        .answer(&Value::Null, &[], &json!({"cmd":"bm.tree"}))
        .unwrap();
    let children = &tree["items"][0]["children"];
    assert_eq!(children[0]["host"], "example.org");
    assert_eq!(children[0]["added"], 2750.0);
    assert_eq!(children[0]["linkable"], true);
    assert_eq!(children[1]["sep"], true);
    assert_eq!(children[2]["linkable"], false);
    assert_eq!(children[3]["folder"], true);
}

#[test]
fn undo_restores_a_folder_at_its_original_index_for_the_right_profile() {
    let profile = Profile {
        id: ID,
        ask: &|method, p| {
            assert_eq!(p["profile"], ID);
            match method {
                "bookmarks.list" => Ok(
                    json!([{"id":"parent","children":[{"id":"other"},{"id":"folder","title":"A",
                "children":[{"id":"link","url":"https://example.org/","title":"Example"}]}]}]),
                ),
                "bookmarks.remove" => Ok(Value::Null),
                "bookmarks.addFolder" => {
                    assert_eq!(
                        p,
                        json!({"profile":ID,"name":"A","folder":"parent","index":1})
                    );
                    Ok(json!({"id":"restored"}))
                }
                "bookmarks.add" => {
                    assert_eq!(p["folder"], "restored");
                    assert_eq!(p["index"], 0);
                    Ok(json!({"id":"restored-child"}))
                }
                _ => panic!("unexpected request {method}"),
            }
        },
    };
    let other = Profile {
        id: "other",
        ask: &|_, _| panic!("cannot undo other profiles"),
    };
    assert_eq!(
        profile
            .answer(&Value::Null, &[], &json!({"cmd":"bm.delete","id":"FOLDER"}))
            .unwrap(),
        true
    );
    let undo = json!({"cmd":"bm.undo"});
    assert_eq!(other.answer(&Value::Null, &[], &undo).unwrap(), false);
    assert_eq!(
        profile.answer(&Value::Null, &[], &undo).unwrap(),
        "restored"
    );
    assert_eq!(profile.answer(&Value::Null, &[], &undo).unwrap(), false);
}

#[test]
#[ignore = "requires TUFF_CORE pointing at the built Swift executable"]
fn swift_page_round_trip() {
    use crate::core::Process;
    let data = tempfile::tempdir().unwrap();
    let process = Process::launch(
        &Process::executable(),
        data.path(),
        &data.path().join("Cache"),
        false,
    );
    let core = &process.client;
    let prefs = json!({"general":{"searchSuggestions":false}});
    let page = |body: Value| {
        Request::new(ID.into(), &prefs, &[], body)
            .answer(core)
            .unwrap()
    };
    let url = "https://www.example.org/reading";
    core.ask(
        "history.record",
        json!({"profile":ID,"url":url,"title":"A reading list"}),
    )
    .unwrap();
    let result = page(json!({"cmd":"history.list"}));
    assert_eq!(result["items"][0]["url"], url);
    let time = result["items"][0]["time"].as_f64().unwrap();
    let counts = page(json!({"cmd":"history.overview","ranges":{"now":[time-1000.,time+1000.]}}));
    assert_eq!(counts["counts"]["now"], 1);
    let rows = suggestions(core, &prefs, ID, &[], "reading list");
    assert!(rows.iter().any(|r| r["url"] == url));
    page(json!({"cmd":"history.delete","urls":[url],"times":[time]}));
    assert_eq!(page(json!({"cmd":"history.list"}))["total"], 0);

    let item = add_bookmark(core, ID, url, "Original").unwrap();
    let renamed = add_bookmark(core, ID, url, "Renamed").unwrap();
    assert_eq!(item["id"], renamed["id"]);
    page(json!({"cmd":"bm.newFolder","name":"Reading"}));
    let tree = page(json!({"cmd":"bm.tree"}));
    let folder = &tree["items"][1]["id"];
    page(json!({"cmd":"bm.move","id":item["id"],"folder":folder,"index":0}));
    assert_eq!(
        bookmark_urls(core, ID, folder.as_str().unwrap()).unwrap(),
        [url]
    );
    assert_eq!(
        page(json!({"cmd":"bm.tree"}))["items"][0]["children"][0]["title"],
        "Renamed"
    );
}
