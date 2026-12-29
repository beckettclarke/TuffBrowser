//! Resumable HTTP transfers. The UI owns Job and answers picker and cookie requests.
//! Workers never use COM. Holding the run lock for a write makes pause a hard boundary:
//! an old connection cannot write another byte once the file is handed to a new job.
use super::{clean_name, url_name};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    path::PathBuf,
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};
use ureq::{
    Agent, Body,
    http::Response,
    tls::{RootCerts, TlsConfig, TlsProvider},
};
use url::Url;

const OPEN: i64 = i64::MAX;
const MIN_SPLIT: i64 = 1 << 20;
const TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Segment {
    pub start: i64,
    pub pos: i64,
    pub end: i64,
}

impl Segment {
    fn new(start: i64, end: i64) -> Self {
        Self {
            start,
            pos: start,
            end,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Transfer {
    pub url: String,
    pub total: i64,
    pub segments: Vec<Segment>,
    #[serde(rename = "eTag", alias = "etag")]
    pub tag: Option<String>,
    pub last_modified: Option<String>,
    pub accepts_ranges: bool,
    pub part_path: Option<PathBuf>,
    pub destination: Option<PathBuf>,
    #[serde(default)]
    pub overwrite: bool,
    #[serde(skip)]
    pub private: bool,
    #[serde(default)]
    pub headers: HashMap<String, String>,
}

impl Transfer {
    pub fn new(url: &str) -> Self {
        Self {
            url: url.into(),
            total: -1,
            segments: vec![],
            tag: None,
            last_modified: None,
            accepts_ranges: false,
            part_path: None,
            destination: None,
            overwrite: false,
            private: false,
            headers: HashMap::new(),
        }
    }

    pub fn received(&self) -> i64 {
        self.segments
            .iter()
            .map(|s| s.pos.saturating_sub(s.start))
            .fold(0, i64::saturating_add)
    }

    fn restart(&mut self) {
        self.tag = None;
        self.last_modified = None;
        self.total = -1;
        self.accepts_ranges = false;
        self.segments = vec![Segment::new(0, OPEN)];
    }

    fn validator(&self) -> Option<&str> {
        self.tag
            .as_deref()
            .filter(|s| !s.is_empty() && !s.starts_with("W/"))
            .or(self.last_modified.as_deref().filter(|s| !s.is_empty()))
    }

    fn reconcile(&mut self, len: i64) {
        if self.segments.is_empty() {
            self.segments.push(Segment::new(0, OPEN));
            return;
        }
        // Positions saved before a crash can point past the end of a shortened part.
        self.segments.sort_by_key(|s| s.start);
        let mut end = 0;
        for s in &mut self.segments {
            if s.start != end || s.start > s.pos || s.pos > s.end {
                self.restart();
                return;
            }
            s.pos = s.pos.min(len).max(s.start);
            end = s.end;
        }
        // A matching size alone cannot identify the file after a pause.
        // A complete part only needs its final rename, even without If-Range.
        let incomplete = self.segments.iter().any(|s| s.pos < s.end);
        if end != (if self.total < 0 { OPEN } else { self.total })
            || incomplete && (len == 0 || !self.accepts_ranges || self.validator().is_none())
        {
            self.restart();
        }
    }

    pub fn discard(&self) {
        if let Some(path) = &self.part_path
            && path.extension().is_some_and(|s| s == "tuffpart")
        {
            let _ = fs::remove_file(path);
        }
    }
}

pub(super) fn agent() -> Agent {
    Agent::config_builder()
        .tls_config(
            TlsConfig::builder()
                .provider(TlsProvider::NativeTls)
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .max_redirects(0)
        .http_status_as_error(false)
        .timeout_connect(Some(TIMEOUT))
        .timeout_recv_response(Some(TIMEOUT))
        .timeout_resolve(Some(TIMEOUT))
        .timeout_send_request(Some(TIMEOUT))
        // ureq 3.4 applies this deadline to the entire response, including
        // time spent obeying the user's speed limit.
        .timeout_recv_body(Some(Duration::from_secs(24 * 60 * 60)))
        .build()
        .into()
}

pub(super) struct Limiter {
    limit: u64,
    tokens: f64,
    last: Instant,
}

impl Limiter {
    pub fn new(limit: u64) -> Self {
        Self {
            limit,
            tokens: 0.,
            last: Instant::now(),
        }
    }
    // Reserve before reading. Even a tiny limit across many connections mustn't
    // turn into one full buffer per connection on every trip through the loop.
    fn reserve(&mut self, wanted: usize) -> usize {
        if self.limit == 0 {
            return wanted;
        }
        let now = Instant::now();
        self.tokens = (self.tokens + (now - self.last).as_secs_f64() * self.limit as f64)
            .min(self.limit as f64);
        self.last = now;
        let n = (self.tokens as usize).min(wanted);
        self.tokens -= n as f64;
        n
    }
}

pub(super) enum Request {
    Cookies(String, mpsc::Sender<String>),
    Choose(String, String, mpsc::Sender<Option<(PathBuf, bool)>>),
}

pub(super) struct Job {
    run: Arc<Run>,
    pub requests: mpsc::Receiver<Request>,
}

struct Run {
    state: Mutex<Progress>,
    requests: mpsc::Sender<Request>,
    agent: Agent,
    limiter: Arc<Mutex<Limiter>>,
    cookies: bool,
}

struct Progress {
    transfer: Transfer,
    file: Option<File>,
    // The timestamp spans a single blocking read, excluding time spent
    // waiting for the shared speed limiter, cookie manager or save picker.
    active: HashMap<usize, Option<Instant>>,
    max: usize,
    retries: HashMap<usize, u32>,
    generation: usize,
    waiting: bool,
    result: Option<Result<(), String>>,
}

pub(super) struct Snapshot {
    pub transfer: Transfer,
    pub connections: usize,
    #[cfg(any(windows, test))]
    pub waiting: bool,
    pub result: Option<Result<(), String>>,
}

impl Job {
    pub fn start(
        transfer: Transfer,
        connections: usize,
        limiter: Arc<Mutex<Limiter>>,
        agent: Agent,
        cookies: bool,
        handoff: bool,
    ) -> Self {
        let (requests, rx) = mpsc::channel();
        let run = Arc::new(Run {
            state: Mutex::new(Progress {
                transfer,
                file: None,
                active: HashMap::new(),
                max: connections.clamp(1, 32),
                retries: HashMap::new(),
                generation: 0,
                waiting: handoff,
                result: None,
            }),
            requests,
            agent,
            limiter,
            cookies,
        });
        let job = Self {
            run: run.clone(),
            requests: rx,
        };
        if let Err(e) = thread::Builder::new().spawn(move || {
            let mut p = run.state.lock().unwrap();
            if p.result.is_some() {
                return;
            }
            if let Err(e) = p.prepare() {
                p.fail(e.to_string());
            } else {
                run.fill(&mut p);
            }
        }) {
            job.run.state.lock().unwrap().fail(e.to_string());
        }
        job
    }

    pub fn snapshot(&self) -> Option<Snapshot> {
        // A virus scanner may hold up a write or the final rename. Skip a UI
        // refresh in that case instead of blocking the whole browser.
        let mut p = self.run.state.try_lock().ok()?;
        if p.active.values().flatten().any(|at| at.elapsed() > TIMEOUT) {
            p.fail("The connection timed out".into());
        }
        Some(p.snapshot())
    }

    pub fn pause(&self) -> Snapshot {
        let mut p = self.run.state.lock().unwrap();
        let snapshot = p.snapshot();
        if p.result.is_none() {
            p.fail("Paused".into());
        }
        snapshot
    }

    #[cfg(windows)]
    pub fn cancel_handoff(&self) -> bool {
        let mut p = self.run.state.lock().unwrap();
        if !p.waiting {
            return false;
        }
        p.fail("Stopped".into());
        p.transfer.discard();
        true
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        let mut p = self.run.state.lock().unwrap();
        if p.result.is_none() {
            p.fail("Stopped".into());
        }
    }
}

impl Progress {
    fn snapshot(&self) -> Snapshot {
        Snapshot {
            transfer: self.transfer.clone(),
            connections: self.active.len(),
            #[cfg(any(windows, test))]
            waiting: self.waiting,
            result: self.result.clone(),
        }
    }

    fn prepare(&mut self) -> std::io::Result<()> {
        let t = &mut self.transfer;
        let mut len = 0;
        if let Some(path) = &t.part_path {
            if path.extension().is_none_or(|s| s != "tuffpart") || t.destination.is_none() {
                return Err(std::io::Error::other("Invalid partial download"));
            }
            super::prepare_folder(path)?;
            let f = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(false)
                .open(path)?;
            len = f.metadata()?.len() as i64;
            self.file = Some(f);
        }
        t.reconcile(len);
        Ok(())
    }

    fn place(&mut self, path: PathBuf) -> std::io::Result<()> {
        super::prepare_folder(&path)?;
        for n in 1.. {
            let mut part = path.as_os_str().to_owned();
            if n > 1 {
                part.push(format!(".{n}"));
            }
            part.push(".tuffpart");
            match File::create_new(&part) {
                Ok(f) => {
                    self.file = Some(f);
                    self.transfer.destination = Some(path);
                    self.transfer.part_path = Some(part.into());
                    return Ok(());
                }
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        unreachable!()
    }

    fn fail(&mut self, why: String) {
        self.file = None;
        self.result = Some(Err(why));
        self.active.clear();
    }

    fn finish(&mut self) -> std::io::Result<()> {
        let t = &self.transfer;
        let (Some(file), Some(part), Some(destination)) =
            (self.file.take(), &t.part_path, &t.destination)
        else {
            return Err(std::io::Error::other("Nowhere to save"));
        };
        file.set_len(t.total as u64)?;
        file.sync_all()?;
        drop(file);
        // Mark the file before it becomes visible under the final name, even
        // if the browser closes before the UI sees the completion.
        super::platform::mark(part, if t.private { "about:internet" } else { &t.url });
        if t.overwrite {
            fs::rename(part, destination)?;
        } else {
            // A file might have appeared since the download was started. Keep
            // our part for retry if we cannot claim the destination.
            let mut temp = tempfile::TempPath::try_from_path(part)?;
            temp.disable_cleanup(true);
            temp.persist_noclobber(destination).map_err(|e| e.error)?;
        }
        self.result = Some(Ok(()));
        Ok(())
    }

    // An idle connection first takes any outstanding range, then the back half
    // of the longest range left. The other worker checks its new end on each write.
    fn next(&mut self) -> Option<usize> {
        let t = &mut self.transfer;
        if let Some(i) = t
            .segments
            .iter()
            .enumerate()
            .position(|(i, s)| s.pos < s.end && !self.active.contains_key(&i))
        {
            return Some(i);
        }
        if !t.accepts_ranges || t.total <= 0 {
            return None;
        }
        let largest = t.segments.iter_mut().max_by_key(|s| s.end - s.pos)?;
        if largest.end - largest.pos < 2 * MIN_SPLIT {
            return None;
        }
        let mid = largest.pos + (largest.end - largest.pos) / 2;
        let end = largest.end;
        largest.end = mid;
        t.segments.push(Segment::new(mid, end));
        Some(t.segments.len() - 1)
    }
}

#[derive(Debug)]
enum Failure {
    Retry(String),
    Changed,
    Fatal(String),
    Stale,
}

struct Worker {
    index: usize,
    generation: usize,
    range: Segment,
    request: Transfer,
    confirm: bool,
}

impl Worker {
    fn current(&self, p: &Progress) -> bool {
        p.result.is_none() && p.generation == self.generation
    }
}

impl Run {
    fn fill(self: &Arc<Self>, p: &mut Progress) {
        while p.active.len() < p.max {
            let Some(index) = p.next() else { break };
            let worker = Worker {
                index,
                generation: p.generation,
                range: p.transfer.segments[index].clone(),
                request: p.transfer.clone(),
                confirm: p.waiting,
            };
            let run = self.clone();
            p.active.insert(index, None);
            let tries = p.retries.get(&index).copied().unwrap_or(0);
            if let Err(e) = thread::Builder::new().spawn(move || {
                if tries > 0 {
                    let delay = (1 << (tries - 1)).min(15);
                    for _ in 0..delay * 10 {
                        if !worker.current(&run.state.lock().unwrap()) {
                            return;
                        }
                        thread::sleep(Duration::from_millis(100));
                    }
                }
                let result = run.fetch(&worker);
                run.ended(worker, result);
            }) {
                p.fail(e.to_string());
                return;
            }
        }
        if p.active.is_empty()
            && let Err(e) = p.finish()
        {
            p.fail(e.to_string());
        }
    }

    fn ended(self: &Arc<Self>, w: Worker, result: Result<(), Failure>) {
        let mut p = self.state.lock().unwrap();
        if !w.current(&p) {
            return;
        }
        p.active.remove(&w.index);
        match result {
            Err(Failure::Fatal(why)) => {
                p.fail(why);
                return;
            }
            Err(Failure::Stale) => return,
            Err(Failure::Changed) => {
                // Invalidate all in-flight responses before the first new write.
                p.generation += 1;
                p.active.clear();
                p.retries.clear();
                if p.generation > 3 {
                    p.fail("The file keeps changing".into());
                    return;
                }
                p.max = 1;
                p.transfer.restart();
            }
            other => {
                let s = &p.transfer.segments[w.index];
                if s.pos == s.end || s.pos > w.range.pos && p.transfer.accepts_ranges {
                    p.retries.remove(&w.index);
                } else if s.pos > 0 && !p.transfer.accepts_ranges {
                    p.fail("The server can’t resume this download".into());
                    return;
                } else {
                    let tries = p.retries.entry(w.index).or_default();
                    *tries += 1;
                    if *tries > 8 || p.waiting {
                        p.fail(match other {
                            Err(Failure::Retry(e)) => e,
                            _ => "The connection dropped".into(),
                        });
                        return;
                    }
                    // A host limiting parallel requests may still accept a single connection.
                    if !p.active.is_empty() {
                        p.max = p.active.len();
                    }
                }
            }
        }
        self.fill(&mut p);
    }

    fn send(&self, w: &Worker) -> Result<Response<Body>, Failure> {
        let t = &w.request;
        let mut address = Url::parse(&t.url).map_err(|e| Failure::Fatal(e.to_string()))?;
        let mut referer = t.headers.get("Referer").cloned();
        let mut range = format!("bytes={}-", w.range.pos);
        if w.range.end != OPEN {
            range.push_str(&(w.range.end - 1).to_string());
        }
        for _ in 0..20 {
            if !matches!(address.scheme(), "http" | "https") {
                return Err(Failure::Fatal(
                    "The site sent the download somewhere it can’t go".into(),
                ));
            }
            address.set_fragment(None);
            if !w.current(&self.state.lock().unwrap()) {
                return Err(Failure::Stale);
            }
            let mut req = self
                .agent
                .get(address.as_str())
                .header("Accept-Encoding", "identity")
                .header("Range", &range);
            if let Some(ua) = t.headers.get("User-Agent") {
                req = req.header("User-Agent", ua);
            }
            if let Some(from) = &referer {
                req = req.header("Referer", from);
            }
            if let Some(tag) = t.validator() {
                req = req.header("If-Range", tag);
            }
            if self.cookies {
                let (tx, rx) = mpsc::channel();
                self.requests
                    .send(Request::Cookies(address.to_string(), tx))
                    .map_err(|_| Failure::Stale)?;
                if let Ok(value) = rx.recv_timeout(TIMEOUT)
                    && !value.is_empty()
                {
                    req = req.header("Cookie", value);
                }
            }
            if !w.current(&self.state.lock().unwrap()) {
                return Err(Failure::Stale);
            }
            let response = req.call().map_err(|e| Failure::Retry(e.to_string()))?;
            if !matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
                return Ok(response);
            }
            address = address
                .join(header(&response, "location").unwrap_or(""))
                .map_err(|e| Failure::Fatal(e.to_string()))?;
            referer = referer.and_then(|s| referrer(&s, address.as_str()));
        }
        Err(Failure::Fatal(
            "The site keeps redirecting the download".into(),
        ))
    }

    fn fetch(self: &Arc<Self>, w: &Worker) -> Result<(), Failure> {
        let mut response = self.send(w)?;
        let code = response.status().as_u16();
        let tag = header(&response, "etag").map(String::from);
        let modified = header(&response, "last-modified").map(String::from);
        let length = header(&response, "content-length")
            .and_then(|s| s.parse::<i64>().ok())
            .filter(|&n| n >= 0);
        if header(&response, "content-encoding")
            .is_some_and(|s| !s.eq_ignore_ascii_case("identity"))
        {
            return Err(Failure::Fatal("The server sent compressed data".into()));
        }
        let mut available = OPEN;
        let total = match code {
            206 => {
                let (start, end, total) = header(&response, "content-range")
                    .and_then(content_range)
                    .ok_or_else(|| Failure::Fatal("Invalid download range".into()))?;
                if start != w.range.pos || length.is_some_and(|n| n != end - start) {
                    return Err(Failure::Fatal("The server sent the wrong range".into()));
                }
                available = end;
                total
            }
            200 => length.unwrap_or(-1),
            408 | 429 | 500.. => return Err(Failure::Retry(format!("The server said {code}"))),
            404 => return Err(Failure::Fatal("The file isn’t there any more (404)".into())),
            403 => return Err(Failure::Fatal("The server refused it (403)".into())),
            _ => return Err(Failure::Fatal(format!("The server said {code}"))),
        };
        if w.confirm && (code != 206 || total != w.request.total) {
            return Err(Failure::Fatal(
                "The browser should finish this download".into(),
            ));
        }
        if w.request.accepts_ranges
            && (code != 206
                || w.request.total != total
                || w.request
                    .tag
                    .as_ref()
                    .zip(tag.as_ref())
                    .is_some_and(|(a, b)| a != b)
                || w.request.tag.is_none()
                    && w.request
                        .last_modified
                        .as_ref()
                        .zip(modified.as_ref())
                        .is_some_and(|(a, b)| a != b))
        {
            return Err(Failure::Changed);
        }
        let (destination, overwrite) = if let Some(path) = &w.request.destination {
            (path.clone(), w.request.overwrite)
        } else {
            let name = suggested_name(header(&response, "content-disposition"), &w.request.url);
            let mime = header(&response, "content-type")
                .unwrap_or("")
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .to_owned();
            let (tx, rx) = mpsc::channel();
            self.requests
                .send(Request::Choose(name, mime, tx))
                .map_err(|_| Failure::Stale)?;
            rx.recv()
                .ok()
                .flatten()
                .ok_or_else(|| Failure::Fatal("Stopped".into()))?
        };
        {
            let mut p = self.state.lock().unwrap();
            if !w.current(&p) {
                return Err(Failure::Stale);
            }
            if p.file.is_none() {
                p.place(destination)
                    .map_err(|e| Failure::Fatal(e.to_string()))?;
                p.transfer.overwrite = overwrite;
            }
            p.waiting = false;
            let t = &mut p.transfer;
            t.total = total;
            t.accepts_ranges = code == 206;
            if t.tag.is_none() {
                t.tag = tag;
            }
            if t.last_modified.is_none() {
                t.last_modified = modified;
            }
            let s = &mut t.segments[w.index];
            if s.end == OPEN && total >= 0 {
                s.end = total;
            }
            self.fill(&mut p);
        }

        let mut reader = response.body_mut().as_reader();
        let mut buffer = vec![0; 128 * 1024];
        loop {
            let wanted = {
                let p = self.state.lock().unwrap();
                if !w.current(&p) {
                    return Err(Failure::Stale);
                }
                let s = &p.transfer.segments[w.index];
                (s.end.min(available) - s.pos).min(buffer.len() as i64) as usize
            };
            if wanted == 0 {
                break;
            }
            let capacity = self.limiter.lock().unwrap().reserve(wanted);
            if capacity == 0 {
                thread::sleep(Duration::from_millis(20));
                continue;
            }
            {
                let mut p = self.state.lock().unwrap();
                if !w.current(&p) {
                    return Err(Failure::Stale);
                }
                p.active.insert(w.index, Some(Instant::now()));
            }
            let read = reader
                .read(&mut buffer[..capacity])
                .map_err(|e| Failure::Retry(e.to_string()))?;
            if read < capacity {
                self.limiter.lock().unwrap().tokens += (capacity - read) as f64;
            }
            let mut p = self.state.lock().unwrap();
            if !w.current(&p) {
                return Err(Failure::Stale);
            }
            p.active.insert(w.index, None);
            let Progress {
                transfer: t, file, ..
            } = &mut *p;
            let s = &mut t.segments[w.index];
            if read == 0 {
                if s.end == OPEN {
                    t.total = s.pos;
                    s.end = s.pos;
                }
                break;
            }
            let n = read.min((s.end - s.pos) as usize);
            let file = file.as_mut().unwrap();
            file.seek(SeekFrom::Start(s.pos as u64))
                .and_then(|_| file.write_all(&buffer[..n]))
                .map_err(|e| Failure::Fatal(format!("Couldn’t write the file: {e}")))?;
            s.pos += n as i64;
        }
        Ok(())
    }
}

fn header<'a>(response: &'a Response<Body>, key: &str) -> Option<&'a str> {
    response.headers().get(key)?.to_str().ok()
}

fn content_range(raw: &str) -> Option<(i64, i64, i64)> {
    let (unit, body) = raw.split_once(' ')?;
    if !unit.eq_ignore_ascii_case("bytes") {
        return None;
    }
    let (range, total) = body.split_once('/')?;
    let (start, last) = range.split_once('-')?;
    let start = start.parse::<i64>().ok()?;
    let end = last.parse::<i64>().ok()?.checked_add(1)?;
    let total = total.parse::<i64>().ok()?;
    (start >= 0 && start < end && end <= total).then_some((start, end, total))
}

pub(super) fn referrer(from: &str, to: &str) -> Option<String> {
    let mut from = Url::parse(from).ok()?;
    let to = Url::parse(to).ok()?;
    if !matches!(from.scheme(), "http" | "https")
        || from.scheme() == "https" && to.scheme() != "https"
    {
        return None;
    }
    from.set_fragment(None);
    let _ = from.set_username("");
    let _ = from.set_password(None);
    if from.origin() == to.origin() {
        Some(from.into())
    } else {
        Some(format!("{}/", from.origin().ascii_serialization()))
    }
}

fn suggested_name(disposition: Option<&str>, url: &str) -> String {
    let mut name = None;
    for part in disposition.unwrap_or_default().split(';').skip(1) {
        if let Some((key, value)) = part.trim().split_once('=') {
            let value = value.trim().trim_matches('"');
            if key.trim().eq_ignore_ascii_case("filename*")
                && let Some(raw) = value.splitn(3, '\'').nth(2).filter(|s| !s.is_empty())
            {
                return clean_name(&super::decode(raw));
            }
            if key.trim().eq_ignore_ascii_case("filename") && !value.is_empty() {
                name = Some(clean_name(value));
            }
        }
    }
    name.unwrap_or_else(|| url_name(url))
}
