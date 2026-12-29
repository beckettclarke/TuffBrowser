use super::*;
use crate::core::Process;
use std::{
    io::{BufRead, BufReader, Write},
    net::{TcpListener, TcpStream},
    sync::atomic::{AtomicBool, Ordering},
    thread,
};
use tempfile::{TempDir, tempdir};

fn manager(dir: &TempDir) -> Downloads {
    let path = dir.path();
    let process = Process::launch(&path.join("absent"), path, path, true);
    let mut d = Downloads::new(path, process.client.clone());
    d.configure(&json!({"downloads":{"folderPath":path}}));
    d
}

#[test]
fn names_and_referrers() {
    for (input, expected) in [
        ("../../evil.exe", "_.._evil.exe"),
        ("CON?.txt", "CON_.txt"),
        ("  ..", "Download"),
        ("ok.pdf", "ok.pdf"),
        ("con.txt", "_con.txt"),
        ("COM1", "_COM1"),
        ("LPT².pdf", "_LPT².pdf"),
        ("Computer.txt", "Computer.txt"),
        ("a\nb:c", "a_b_c"),
    ] {
        assert_eq!(clean_name(input), expected);
    }
    assert_eq!(
        url_name("https://example.org/a%20b+%2F.txt?name=z"),
        "a b+_.txt"
    );
    let long = clean_name(&format!("{}.pdf", "🌳".repeat(100)));
    assert!(long.ends_with(".pdf") && long.encode_utf16().count() <= 200);
    let from = "https://a.example/x?y#z";
    assert_eq!(
        transfer::referrer(from, "https://a.example/f").unwrap(),
        "https://a.example/x?y"
    );
    assert_eq!(
        transfer::referrer(from, "https://b.example/f").unwrap(),
        "https://a.example/"
    );
    assert_eq!(transfer::referrer(from, "http://a.example/f"), None);
    assert_eq!(
        transfer::referrer("tuff://downloads", "https://a.example"),
        None
    );
}

#[test]
fn loads_existing_history_and_keeps_sessions_separate() {
    let temp = tempdir().unwrap();
    let history = temp.path().join("downloads.json");
    let url = "https://example.org/test.zip";
    let item = json!({"id":Uuid::new_v4(),"url":url,"path":temp.path().join("test.zip"),"state":"Running",
        "started":"2026-12-20T13:00:01.1234567+00:00","received":1234,"total":5000});
    let mut resumable = item.clone();
    resumable["id"] = json!(Uuid::new_v4());
    resumable["transfer"] = json!({"url":url,"total":5000,"segments":[{"start":0,"pos":1234,"end":5000}],
        "eTag":"\"first\"","lastModified":null,"acceptsRanges":true,"partPath":temp.path().join("test.zip.tuffpart"),
        "destination":temp.path().join("test.zip"),"headers":{"User-Agent":"Tuff"}});
    save(&history, &json!([item, resumable]));
    let mut d = manager(&temp);
    let state = d
        .answer(&json!({"cmd":"dl.state","detail":resumable["id"]}))
        .unwrap();
    assert_eq!(state["http"][0]["state"], "failed");
    assert_eq!(state["http"][1]["state"], "paused");
    assert_eq!(state["detail"]["segments"], json!([[0, 1234, 5000]]));
    assert_eq!(state["detail"]["etag"], "\"first\"");
    assert_eq!(state["detail"]["category"], "archive");
    assert_eq!(d.free("test.zip", None), temp.path().join("test (1).zip"));
    let private = Item::new(
        "https://private.example",
        temp.path().join("hidden"),
        true,
        None,
    );
    d.items.push(private);
    assert_eq!(
        d.answer(&json!({"cmd":"dl.http","id":item["id"],"action":"remove","isPrivate":true}))
            .unwrap(),
        false
    );
    let state = d
        .answer(&json!({"cmd":"dl.state","isPrivate":true}))
        .unwrap();
    assert_eq!(state["http"].as_array().unwrap().len(), 1);
    assert_eq!(state["torrentsEnabled"], false);
    d.save();
    assert!(
        !fs::read_to_string(&history)
            .unwrap()
            .contains("private.example")
    );
    d.forget_private();
    d.answer(&json!({"cmd":"dl.clear"})).unwrap();
    assert_eq!(d.items.len(), 1);
    d.configure(&json!({"privacy":{"saveHistory":false}}));
    drop(d);
    assert!(!history.exists());
}

#[test]
fn torrent_opt_in_private_boundaries_and_picker_paths() {
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    let offer = json!({"cmd":"dl.add","text":"ab".repeat(20)});
    assert!(d.offer_confirmation(&offer).is_some());
    for mut request in [offer.clone(), json!({"cmd":"dl.openTorrent"})] {
        request["isPrivate"] = json!(true);
        assert!(d.offer_confirmation(&request).is_none());
    }
    assert!(
        d.offer_confirmation(&json!({"cmd":"dl.add","text":"https://example.com/abc"}))
            .is_none()
    );
    for cmd in [
        "dl.openTorrent",
        "dl.torrents",
        "dl.pending",
        "dl.create",
        "dl.torrent",
    ] {
        assert!(
            d.answer(&json!({"cmd":cmd,"isPrivate":true}))
                .unwrap_err()
                .contains("Incognito")
        );
    }
    assert!(
        d.answer(&json!({"cmd":"dl.add","isPrivate":true,"text":"magnet:?xt=urn:btih:test"}))
            .is_err()
    );
    assert!(
        d.answer(&json!({"cmd":"dl.pending","add":true,"path":dir.path().join("unexpected")}))
            .is_err()
    );
    assert!(
        d.answer(&json!({"cmd":"dl.create","path":dir.path(),"private":true}))
            .unwrap_err()
            .contains("picker")
    );
    assert!(
        d.answer(&json!({"cmd":"dl.setting","scope":"torrent","key":"folder","value":dir.path()}))
            .is_err()
    );
    assert!(
        d.answer(
            &json!({"cmd":"dl.setting","scope":"torrent","key":"ipFilterPath","value":"other"})
        )
        .is_err()
    );
    assert_eq!(
        d.answer(&json!({"cmd":"dl.torrents","enabled":true}))
            .unwrap(),
        true
    );
    assert!(d.offer_confirmation(&offer).is_none());
    d.event("torrents.settings", &json!({"settings":{"maxPeers":300}}));
    let choices: Value = load(&dir.path().join("torrents.json"));
    assert_eq!(
        choices,
        json!({"enabled":true,"choiceMade":true,"settings":{"maxPeers":300}})
    );
    d.answer(&json!({"cmd":"dl.torrents","enabled":false}))
        .unwrap();
    assert_eq!(
        d.offer_confirmation(&offer).is_some(),
        platform::other(true).is_none()
    );
}

#[test]
fn settings_are_clamped_and_saved() {
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    for (key, value) in [("maxActive", 0), ("connections", 99), ("speedLimit", -1)] {
        d.answer(&json!({"cmd":"dl.setting","scope":"http","key":key,"value":value}))
            .unwrap();
    }
    let state = manager(&dir).answer(&json!({"cmd":"dl.settings"})).unwrap();
    assert_eq!(state["http"]["maxActive"], 1);
    assert_eq!(state["http"]["connections"], 32);
    assert_eq!(state["http"]["speedLimit"], 0);
}

const SIZE: usize = 5 * 1024 * 1024 + 37;

struct Server {
    address: String,
    requests: Arc<Mutex<Vec<String>>>,
    changed: Arc<AtomicBool>,
    stopped: Arc<AtomicBool>,
}

impl Server {
    fn new() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let server = Self {
            address: listener.local_addr().unwrap().to_string(),
            requests: Default::default(),
            changed: Default::default(),
            stopped: Default::default(),
        };
        let stopped = server.stopped.clone();
        let requests = server.requests.clone();
        let changed = server.changed.clone();
        thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                if stopped.load(Ordering::SeqCst) {
                    break;
                }
                let requests = requests.clone();
                let changed = changed.clone();
                thread::spawn(move || {
                    let _ = respond(stream, &requests, &changed);
                });
            }
        });
        server
    }
    fn url(&self, path: &str) -> String {
        format!("http://{}/{path}", self.address)
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(&self.address);
    }
}

fn bytes(offset: usize, n: usize, changed: bool) -> Vec<u8> {
    (offset..offset + n)
        .map(|i| (i % 251) as u8 + changed as u8)
        .collect()
}

fn respond(
    mut stream: TcpStream,
    requests: &Mutex<Vec<String>>,
    changed: &AtomicBool,
) -> std::io::Result<()> {
    let mut request = String::new();
    let mut reader = BufReader::new(&stream);
    while !request.ends_with("\r\n\r\n") {
        if reader.read_line(&mut request)? == 0 {
            return Ok(());
        }
    }
    let request = request.to_ascii_lowercase();
    requests.lock().unwrap().push(request.clone());
    if request.starts_with("get /moved ") {
        return write!(
            stream,
            "HTTP/1.1 302 Found\r\nLocation: /real\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
    }
    if request.starts_with("get /unknown ") {
        return write!(
            stream,
            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nunknown length"
        );
    }
    if request.starts_with("get /bad ") {
        return write!(
            stream,
            "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 5-10/11\r\nContent-Length: 6\r\nConnection: close\r\n\r\nbroken"
        );
    }
    if request.starts_with("get /empty ") {
        return write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
    }
    let changed = changed.load(Ordering::SeqCst);
    let tag = if changed { "\"v2\"" } else { "\"v1\"" };
    let mut start = 0;
    let mut end = SIZE;
    let range = request
        .lines()
        .find_map(|line| line.strip_prefix("range: bytes="));
    let validator = request
        .lines()
        .find_map(|line| line.strip_prefix("if-range: "));
    if !request.starts_with("get /whole ")
        && let Some(range) = range
        && validator.is_none_or(|v| v == tag)
    {
        let (first, last) = range.split_once('-').unwrap();
        start = first.parse().unwrap();
        if !last.is_empty() {
            end = last.parse::<usize>().unwrap() + 1;
        }
        write!(
            stream,
            "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{SIZE}\r\n",
            end - 1
        )?;
    } else {
        write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Disposition: attachment; filename=\"ignored\"; filename*=UTF-8''hello%20there.bin\r\n"
        )?;
    }
    write!(
        stream,
        "Content-Length: {}\r\nETag: {tag}\r\nConnection: close\r\n\r\n",
        end - start
    )?;
    for at in (start..end).step_by(65536) {
        stream.write_all(&bytes(at, (end - at).min(65536), changed))?;
        if request.starts_with("get /slow ") && !changed {
            thread::sleep(Duration::from_millis(5));
        }
    }
    Ok(())
}

fn wait_for(d: &mut Downloads, predicate: impl Fn(&Downloads) -> bool) {
    let start = Instant::now();
    loop {
        d.tick();
        if predicate(d) {
            return;
        }
        assert!(
            start.elapsed() < Duration::from_secs(10),
            "{}",
            d.state(&json!({}))
        );
        thread::sleep(Duration::from_millis(3));
    }
}

#[test]
fn custom_folder_is_created_on_demand_and_never_redirected_on_error() {
    let server = Server::new();
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    let folder = dir.path().join("new").join("files");
    d.configure(&json!({"downloads":{"folderPath":folder}}));
    assert_eq!(d.folder, folder);
    assert!(!folder.exists());
    let add = json!({"cmd":"dl.add","text":server.url("unknown")});
    d.answer(&add).unwrap();
    wait_for(&mut d, |d| d.running(false) == 0);
    let file = folder.join("unknown");
    assert_eq!(fs::read(&file).unwrap(), b"unknown length");

    d.configure(&json!({"downloads":{"folderPath":file}}));
    assert_eq!(d.folder, file);
    d.answer(&add).unwrap();
    wait_for(&mut d, |d| d.running(false) == 0);
    assert_eq!(d.items[0].path, file.join("unknown"));
    assert_eq!(d.items[0].state, State::Failed);
    let reason = d.items[0].reason.as_deref().unwrap();
    assert!(reason.contains("download folder"));
    assert!(reason.contains(&file.display().to_string()));
    assert_eq!(fs::read(file).unwrap(), b"unknown length");
    assert!(prepare_folder(Path::new("relative/file")).is_err());
    d.configure(&json!({"downloads":{"folderPath":"relative"}}));
    assert!(
        d.answer(&json!({"cmd":"dl.pending","add":true}))
            .unwrap_err()
            .contains("full path")
    );
    d.configure(&json!({"downloads":{"folderPath":""}}));
    assert_eq!(d.folder, default_folder());
}

#[test]
fn several_connections_follow_redirects_then_queue_a_single_connection_download() {
    let server = Server::new();
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    d.http.max_active = 1;
    d.answer(
        &json!({"cmd":"dl.add","text":format!("{}\n{}",server.url("moved"),server.url("whole"))}),
    )
    .unwrap();
    assert_eq!(d.items[0].state, State::Queued);
    assert_eq!(d.items[1].state, State::Running);
    wait_for(&mut d, |d| {
        d.items.iter().all(|i| i.state == State::Finished)
    });
    for name in ["moved", "hello there.bin"] {
        assert_eq!(
            fs::read(dir.path().join(name)).unwrap(),
            bytes(0, SIZE, false)
        );
    }
    let requests = server.requests.lock().unwrap();
    assert!(
        requests
            .iter()
            .filter(|s| s.starts_with("get /real "))
            .count()
            >= 3
    );
    assert_eq!(
        requests
            .iter()
            .filter(|s| s.starts_with("get /whole "))
            .count(),
        1
    );
    assert!(!dir.path().join("moved.tuffpart").exists());
}

#[test]
fn resume_from_disk_never_mixes_two_versions() {
    for changed in [false, true] {
        let server = Server::new();
        let dir = tempdir().unwrap();
        let mut d = manager(&dir);
        *d.limiter.lock().unwrap() = Limiter::new(1_000_000);
        d.answer(&json!({"cmd":"dl.add","text":server.url("slow")}))
            .unwrap();
        wait_for(&mut d, |d| d.items[0].received > 100_000);
        d.answer(&json!({"cmd":"dl.pauseAll"})).unwrap();
        assert_eq!(d.items[0].state, State::Paused);
        assert!(d.items[0].received < SIZE as i64);
        let id = d.items[0].id.clone();
        drop(d);
        server.requests.lock().unwrap().clear();
        server.changed.store(changed, Ordering::SeqCst);
        let mut next = manager(&dir);
        next.answer(&json!({"cmd":"dl.http","action":"resume","id":id}))
            .unwrap();
        wait_for(&mut next, |d| d.items[0].state == State::Finished);
        assert!(
            server
                .requests
                .lock()
                .unwrap()
                .iter()
                .any(|s| s.contains("if-range: \"v1\""))
        );
        let got = fs::read(dir.path().join("slow")).unwrap();
        assert!(got == bytes(0, SIZE, changed));
    }
}

#[test]
fn browser_handoff_validates_size_and_uses_current_cookies() {
    let server = Server::new();
    let dir = tempdir().unwrap();
    for same in [false, true] {
        let mut transfer = Transfer::new(&server.url("moved"));
        transfer.destination = Some(dir.path().join("file"));
        transfer.total = if same { SIZE as i64 } else { 123 };
        let job = Job::start(
            transfer,
            4,
            Arc::new(Mutex::new(Limiter::new(0))),
            transfer::agent(),
            true,
            true,
        );
        let start = Instant::now();
        loop {
            while let Ok(request) = job.requests.try_recv() {
                let Request::Cookies(url, reply) = request else {
                    panic!("Unexpected picker");
                };
                reply
                    .send(if url.ends_with("real") {
                        "a=b".into()
                    } else {
                        "c=d".into()
                    })
                    .unwrap();
            }
            let Some(snapshot) = job.snapshot() else {
                continue;
            };
            if let Some(result) = snapshot.result {
                assert_eq!(result.is_ok(), same);
                assert_eq!(snapshot.waiting, !same);
                assert_eq!(dir.path().join("file").exists(), same);
                break;
            }
            assert!(start.elapsed() < Duration::from_secs(10));
            thread::sleep(Duration::from_millis(3));
        }
    }
    assert!(server.requests.lock().unwrap().iter().all(|s| {
        if s.starts_with("get /moved") {
            s.contains("cookie: c=d")
        } else {
            s.contains("cookie: a=b")
        }
    }));
}

#[test]
fn unknown_lengths_empty_files_and_malformed_ranges() {
    let dir = tempdir().unwrap();
    let server = Server::new();
    let mut d = manager(&dir);
    let addresses = ["unknown", "empty", "bad"]
        .map(|p| server.url(p))
        .join("\n");
    assert_eq!(
        d.answer(&json!({"cmd":"dl.add","text":addresses})).unwrap(),
        3
    );
    wait_for(&mut d, |d| d.running(false) == 0);
    assert_eq!(
        fs::read(dir.path().join("unknown")).unwrap(),
        b"unknown length"
    );
    assert_eq!(fs::read(dir.path().join("empty")).unwrap(), b"");
    assert_eq!(d.items[0].state, State::Failed);
    assert!(!dir.path().join("bad").exists());
}

#[test]
fn collision_keeps_the_other_file_and_part_for_a_retry() {
    let temp = tempdir().unwrap();
    let mut d = manager(&temp);
    let path = temp.path().join("other.bin");
    let part = temp.path().join("other.bin.tuffpart");
    fs::write(&path, b"already there").unwrap();
    fs::write(&part, b"new").unwrap();
    let mut transfer = Transfer::new("https://example.org/other.bin");
    transfer.part_path = Some(part.clone());
    transfer.destination = Some(path.clone());
    transfer.accepts_ranges = true;
    transfer.total = 3;
    transfer.segments = vec![transfer::Segment {
        start: 0,
        pos: 3,
        end: 3,
    }];
    let mut item = Item::new(&transfer.url, path.clone(), false, None);
    item.transfer = Some(transfer);
    let id = item.id.clone();
    d.insert(item);
    d.run_queue();
    wait_for(&mut d, |d| d.items[0].state == State::Failed);
    assert_eq!(fs::read(&path).unwrap(), b"already there");
    assert_eq!(fs::read(&part).unwrap(), b"new");
    fs::remove_file(&path).unwrap();
    d.answer(&json!({"cmd":"dl.http","id":id,"action":"retry"}))
        .unwrap();
    wait_for(&mut d, |d| d.items[0].state == State::Finished);
    assert_eq!(fs::read(&path).unwrap(), b"new");
    assert!(!part.exists());
}

#[test]
fn stopping_or_forgetting_private_downloads_discards_the_parts() {
    for private in [false, true] {
        let temp = tempdir().unwrap();
        let mut d = manager(&temp);
        let server = Server::new();
        *d.limiter.lock().unwrap() = Limiter::new(1_000_000);
        d.answer(&json!({"cmd":"dl.add","text":server.url("slow"),"isPrivate":private}))
            .unwrap();
        wait_for(&mut d, |d| d.items[0].received > 0);
        let part = d.items[0]
            .transfer
            .as_ref()
            .unwrap()
            .part_path
            .clone()
            .unwrap();
        assert!(part.exists());
        if private {
            d.forget_private();
            assert!(d.items.is_empty());
            assert!(d.take_started().is_none());
        } else {
            let id = d.items[0].id.clone();
            d.answer(&json!({"cmd":"dl.http","id":id,"action":"stop"}))
                .unwrap();
            assert_eq!(d.items[0].reason.as_deref(), Some("Stopped"));
        }
        assert!(!part.exists());
    }
}

#[test]
fn address_bar_routes_magnets_and_local_torrent_files_to_downloads() {
    let tmp = tempdir().unwrap();
    let path = tmp.path().join("my file.TORRENT");
    fs::write(&path, []).unwrap();
    let url = Url::from_file_path(path).unwrap();
    assert!(Downloads::is_torrent_url(url.as_str()));
    assert!(Downloads::is_torrent_url("MAGNET:?xt=urn:btih:test"));
    assert!(!Downloads::is_torrent_url(
        "https://example.org/file.torrent"
    ));
    assert!(!Downloads::is_torrent_url("magnetic fields"));
}

#[test]
fn resume_without_a_validator_does_not_mix_same_size_files() {
    let server = Server::new();
    server.changed.store(true, Ordering::SeqCst);
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    let path = dir.path().join("file.bin");
    let part = dir.path().join("file.bin.tuffpart");
    fs::write(&part, bytes(0, 1024, false)).unwrap();
    let mut transfer = Transfer::new(&server.url("real"));
    transfer.destination = Some(path.clone());
    transfer.part_path = Some(part);
    transfer.accepts_ranges = true;
    transfer.total = SIZE as i64;
    transfer.segments = vec![transfer::Segment {
        start: 0,
        pos: 1024,
        end: SIZE as i64,
    }];
    let mut item = Item::new(&transfer.url, path.clone(), false, None);
    item.transfer = Some(transfer);
    d.insert(item);
    d.run_queue();
    wait_for(&mut d, |d| d.items[0].state == State::Finished);
    assert!(fs::read(path).unwrap() == bytes(0, SIZE, true));
}

#[test]
fn history_limit_keeps_older_resumable_downloads() {
    let dir = tempdir().unwrap();
    let mut d = manager(&dir);
    let mut slow = Item::new(
        "https://example.org/slow",
        dir.path().join("slow"),
        false,
        None,
    );
    slow.state = State::Paused;
    slow.transfer = Some(Transfer::new(&slow.url));
    let id = slow.id.clone();
    d.insert(slow);
    for _ in 0..501 {
        let mut done = Item::new(
            "https://example.org/done",
            dir.path().join("done"),
            false,
            None,
        );
        done.finish();
        d.insert(done);
    }
    drop(d);
    let d = manager(&dir);
    assert_eq!(d.items.len(), 501);
    assert_eq!(d.items[500].id, id);
    assert_eq!(d.items[500].state, State::Paused);
}
