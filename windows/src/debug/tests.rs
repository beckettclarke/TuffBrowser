use super::*;
use picture::Picture;
use std::{fs, sync::mpsc};

fn example() -> Value {
    json!({
        "tabs":[{"id":"background","loading":true},{"id":"here","loading":false,
                 "title":"Test Page","url":"https://example.com"}],
        "selected":"here",
        "extensions":[{"name":"Dark Reader","id":"eimadpbcbfnmbkopoojfekhnkhdbieeh","version":"1"}]
    })
}

#[test]
fn tour_completes_in_order() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("script.log");
    let mut driver = DebugScript::start(
        include_str!("../../scripts/tour.txt"),
        Some(File::create(&path).unwrap()),
    );
    let state = example();
    let mut now = Instant::now();
    let mut shots = Vec::new();
    let mut actions = Vec::new();
    let mut scripts = Vec::new();
    for _ in 0..3000 {
        match driver.advance(now, true, &state) {
            Some(Step::Snapshot(path)) => shots.push(path),
            Some(Step::JavaScript(code)) => scripts.push(code),
            Some(Step::Chrome(code)) => assert!(code.contains("#menu")),
            Some(Step::Evaluate(_)) => panic!("tour should use js"),
            Some(Step::Host(action)) => actions.push(action),
            None => {}
        }
        if !driver.active {
            break;
        }
        now += Duration::from_millis(80);
    }
    assert!(!driver.active);
    let expected: Vec<_> = [
        "start",
        "page",
        "sidebar",
        "bar",
        "find",
        "card",
        "history",
        "horizontal",
        "extension",
        "popup",
        "settings",
        "settings",
        "settings",
        "settings",
    ]
    .into_iter()
    .enumerate()
    .map(|(index, name)| format!(r"out\{:02}-{name}.png", index + 1))
    .collect();
    assert_eq!(shots, expected);
    assert_eq!(scripts.len(), 2);
    assert_eq!(
        scripts[0],
        "document.title + ' ' + innerWidth + '×' + innerHeight"
    );
    assert!(scripts[1].contains("TUFF_SETTINGS_OK"));
    assert_eq!(actions[0], json!({"cmd":"key","keys":"Escape"}));
    assert_eq!(
        actions[1],
        json!({"cmd":"open","url":"https://example.com"})
    );
    assert!(actions.contains(&json!({"cmd":"type","text":"Ontario"})));
    assert_eq!(
        actions
            .iter()
            .filter(|a| a["cmd"] == "toggleLayout")
            .count(),
        2
    );
    assert!(actions.contains(&json!({"cmd":"menu"})));
    assert!(actions.contains(&json!({"cmd":"checkPanes"})));
    assert!(actions.contains(&json!({"cmd":"promptResult","accepted":false,"values":[]})));
    assert!(actions.contains(&json!({"cmd":"promptResult","accepted":true,"values":[]})));
    let id = &state["extensions"][0]["id"];
    assert!(actions.contains(&json!({"cmd":"extensionAdd","url":id})));
    assert!(actions.contains(&json!({"cmd":"extension","id":id})));
    let pages: Vec<_> = actions
        .iter()
        .filter(|a| a["cmd"] == "settings")
        .map(|a| text(&a["page"]))
        .collect();
    assert_eq!(pages, ["theme", "extensions", "privacy", "sync"]);
    let log = fs::read_to_string(path).unwrap();
    assert!(log.ends_with("done\n"));
    assert!(!log.contains("FAILED"));
    assert!(log.contains("Dark Reader 1"));
    assert_eq!(log.matches("loaded in ").count(), 5);
}

#[test]
fn waits_for_the_selected_page_without_blocking() {
    let mut driver = DebugScript::start("\u{feff}wait .25; load\r\n; type two  words ", None);
    let mut state = example();
    let start = Instant::now();
    let mut tick = |ms, has_page, state: &Value| {
        driver.advance(start + Duration::from_millis(ms), has_page, state)
    };
    assert_eq!(tick(0, true, &state), None);
    assert_eq!(tick(249, true, &state), None);
    assert_eq!(tick(250, true, &state), None);
    assert_eq!(tick(749, true, &state), None);
    assert_eq!(tick(750, false, &state), None);
    state["tabs"][1]["loading"] = json!(true);
    assert_eq!(tick(900, true, &state), None);
    state["tabs"][1]["loading"] = json!(false);
    assert_eq!(
        tick(901, true, &state),
        Some(Step::Host(json!({"cmd":"type","text":"two  words"})))
    );
}

#[test]
fn asynchronous_results_precede_the_next_command_and_done() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("script.log");
    let mut driver =
        DebugScript::start("js 1; snap out/test.png", Some(File::create(&log).unwrap()));
    let state = example();
    let now = Instant::now();
    let (tx, rx) = mpsc::channel();
    assert_eq!(
        driver.advance(now, true, &state),
        Some(Step::JavaScript("1".into()))
    );
    driver.pending = Some(Pending::Callback(now + Duration::from_secs(1), rx));
    assert_eq!(driver.advance(now, true, &state), None);
    tx.send(Ok("1".into())).unwrap();
    assert_eq!(
        driver.advance(now, true, &state),
        Some(Step::Snapshot("out/test.png".into()))
    );
    let (tx, rx) = mpsc::channel();
    driver.pending = Some(Pending::Callback(now + Duration::from_secs(1), rx));
    driver.advance(now, true, &state);
    assert!(driver.active);
    tx.send(Ok("saved".into())).unwrap();
    driver.advance(now, true, &state);
    driver.advance(now, true, &state);
    assert_eq!(
        fs::read_to_string(log).unwrap(),
        "> js 1\n1\n> snap out/test.png\nsaved\ndone\n"
    );
}

#[test]
fn failures_are_reported_and_the_runner_can_finish() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("script.log");
    let mut driver = DebugScript::start(
        "wait NaN; wait -2; load; bad; prompt maybe; extension click reader",
        Some(File::create(&log).unwrap()),
    );
    let state = example();
    let now = Instant::now();
    for _ in 0..3 {
        driver.advance(now, false, &state);
    }
    let later = now + Duration::from_secs(30);
    for _ in 0..2 {
        driver.advance(later, false, &state);
    }
    assert_eq!(
        driver.advance(later, false, &state),
        Some(Step::Host(
            json!({"cmd":"extension", "id":state["extensions"][0]["id"]})
        ))
    );
    let (_tx, rx) = mpsc::channel();
    driver.pending = Some(Pending::Callback(later, rx));
    driver.advance(later, false, &state);
    let output = fs::read_to_string(log).unwrap();
    assert_eq!(output.matches("FAILED:").count(), 6);
    assert!(output.contains("load timed out"));
    assert!(output.ends_with("done\n"));
}

#[test]
fn window_pixels_round_trip_through_png_and_clip_to_the_page_slot() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("out/image.png");
    let mut base = Picture::from_window(3, 2, vec![0; 24]);
    assert!(base.is_black());
    let page = Picture::from_window(2, 1, vec![0, 0, 255, 0, 255, 0, 0, 0]);
    base.overlay(&page, [-1, 1, 3, 3]);
    assert!(!base.is_black());
    assert!(base.save(&path).unwrap().ends_with("(3×2)"));
    let bytes = fs::read(path).unwrap();
    let restored = Picture::decode(&bytes).unwrap();
    assert!(!restored.is_black());
    let mut reader = png::Decoder::new(std::io::Cursor::new(&bytes))
        .read_info()
        .unwrap();
    let mut pixels = vec![0; reader.output_buffer_size().unwrap()];
    reader.next_frame(&mut pixels).unwrap();
    assert_eq!(&pixels[0..4], &[0, 0, 0, 255]);
    assert_eq!(
        &pixels[12..],
        &[255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255]
    );
}

#[test]
fn javascript_exceptions_are_distinct_from_null() {
    assert_eq!(
        script_result(r#"{"result":{"value":"hello"}}"#).unwrap(),
        r#""hello""#
    );
    assert_eq!(
        script_result(r#"{"result":{"value":null}}"#).unwrap(),
        "null"
    );
    assert!(
        script_result(r#"{"result":{},"exceptionDetails":{"text":"ReferenceError"}}"#)
            .unwrap_err()
            .contains("ReferenceError")
    );
    assert!(script_result("bad json").is_err());
}

#[test]
fn settings_are_delivered_one_per_tick_before_the_next_command() {
    let mut driver = DebugScript::start(
        r#"set {"theme":{"style":"solid","appearance":"light"},"windowsShortcuts":{"newTab":"Ctrl+1"}}; settings theme"#,
        None,
    );
    let mut next = || driver.advance(Instant::now(), false, &Value::Null);
    let mut actions = Vec::new();
    for _ in 0..3 {
        let Some(Step::Host(value)) = next() else {
            panic!("missing setting")
        };
        actions.push(value);
    }
    assert!(actions.contains(&json!({"cmd":"setting","path":["theme","style"],"value":"solid"})));
    assert!(
        actions.contains(&json!({"cmd":"setting","path":["theme","appearance"],"value":"light"}))
    );
    assert!(actions.contains(
        &json!({"cmd":"setting","path":["windowsShortcuts"],"value":{"newTab":"Ctrl+1"}})
    ));
    assert_eq!(
        next(),
        Some(Step::Host(json!({"cmd":"settings","page":"theme"})))
    );
    assert_eq!(next(), None);
    assert!(!driver.is_active());
}

#[test]
fn frames_keep_the_stem_and_wait_for_all_eight_files() {
    let mut driver = DebugScript::start("frames folder/toolbar movement.png; quit", None);
    let mut next = || driver.advance(Instant::now(), true, &Value::Null);
    assert_eq!(next(), None);
    for index in 0..8 {
        assert_eq!(
            next(),
            Some(Step::Snapshot(format!(
                "folder/toolbar movement.{index}.png"
            )))
        );
    }
    assert_eq!(next(), Some(Step::Host(json!({"cmd":"quit"}))));
}
