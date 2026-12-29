//! The core owns the data shared with the other Tuff apps. A single pipe writer
//! orders messages. Answers may arrive in any order, interleaved with events.
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    io::{BufRead, BufReader, Write},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        mpsc::{self, Receiver, Sender},
    },
    thread,
    time::{Duration, Instant},
};

type Answer = Result<Value, String>;
type Pending = Arc<Mutex<HashMap<u64, Sender<Answer>>>>;

enum Request {
    Send(Value, Option<Sender<Answer>>),
    Stopped,
    Quit,
}

#[derive(Clone)]
pub struct Core(Sender<Request>);

pub struct Process {
    pub client: Core,
    pub events: Receiver<Value>,
    worker: Option<thread::JoinHandle<()>>,
}

impl Process {
    pub fn launch(program: &Path, data: &Path, cache: &Path, torrents: bool) -> Self {
        let (tx, rx) = mpsc::channel();
        let (events, inbox) = mpsc::channel();
        let mut command = Command::new(program);
        command
            .env("TUFF_DATA_DIR", data)
            .env("TUFF_CACHE_DIR", cache)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if torrents {
            command.arg("--torrents");
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000); // CREATE_NO_WINDOW
        }
        let stopped = tx.clone();
        let worker = thread::spawn(move || supervise(command, rx, stopped, events, torrents));
        Self {
            client: Core(tx),
            events: inbox,
            worker: Some(worker),
        }
    }

    pub fn executable() -> PathBuf {
        std::env::var_os("TUFF_CORE")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                std::env::current_exe()
                    .unwrap()
                    .with_file_name("core")
                    .join("tuff-core.exe")
            })
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.client.0.send(Request::Quit);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

impl Core {
    pub fn ask(&self, method: &str, params: Value) -> Answer {
        let (tx, rx) = mpsc::channel();
        self.0
            .send(Request::Send(
                json!({"method":method,"params":params}),
                Some(tx),
            ))
            .map_err(|_| "Tuff’s Swift core isn’t running.")?;
        rx.recv_timeout(Duration::from_secs(120))
            .map_err(|err| match err {
                mpsc::RecvTimeoutError::Timeout => "Tuff’s core took too long to respond.",
                _ => "Tuff’s core stopped.",
            })?
    }

    pub fn tell(&self, method: &str, params: Value) {
        let _ = self.0.send(Request::Send(
            json!({"method":method,"params":params}),
            None,
        ));
    }
}

fn supervise(
    mut command: Command,
    requests: Receiver<Request>,
    stopped: Sender<Request>,
    events: Sender<Value>,
    lazy: bool,
) {
    // The torrent engine only needs a process after the first request.
    let mut first = if lazy {
        match requests.recv() {
            Ok(request @ Request::Send(..)) => Some(request),
            _ => return,
        }
    } else {
        None
    };
    let mut failures = 0;
    let mut next = 0u64;
    loop {
        let mut child = match command.spawn() {
            Ok(child) => child,
            Err(e) => {
                let _ = events.send(json!({"event":"log","message":format!("tuff-core: {e}")}));
                return;
            }
        };
        let start = Instant::now();
        let mut input = child.stdin.take().unwrap();
        let output = child.stdout.take().unwrap();
        let errors = child.stderr.take().unwrap();
        let pending = Pending::default();
        let log = events.clone();
        thread::spawn(move || {
            for line in BufReader::new(errors).lines().map_while(Result::ok) {
                let _ = log.send(json!({"event":"log","message":line}));
            }
        });
        let (waiting, notify, done) = (pending.clone(), events.clone(), stopped.clone());
        let reader = thread::spawn(move || {
            for line in BufReader::new(output).lines().map_while(Result::ok) {
                if let Ok(message) = serde_json::from_str::<Value>(&line) {
                    if message["event"].is_string() {
                        let _ = notify.send(message);
                    } else if let Some(id) = message["id"].as_u64()
                        && let Some(reply) = waiting.lock().unwrap().remove(&id)
                    {
                        let _ = reply.send(match message["error"].as_str() {
                            Some(error) => Err(error.to_owned()),
                            None => Ok(message["result"].clone()),
                        });
                    }
                }
            }
            let _ = done.send(Request::Stopped);
        });
        let mut quitting = false;
        let mut broken = false;
        while let Some(request) = first.take().or_else(|| requests.recv().ok()) {
            match request {
                Request::Send(mut value, reply) => {
                    if broken {
                        continue;
                    }
                    if let Some(channel) = reply {
                        next += 1;
                        value["id"] = json!(next);
                        pending.lock().unwrap().insert(next, channel);
                    }
                    if writeln!(input, "{value}").is_err() {
                        broken = true;
                        let _ = child.kill();
                    }
                }
                Request::Stopped => break,
                Request::Quit => {
                    quitting = true;
                    break;
                }
            }
        }
        drop(input); // EOF makes the Swift process flush its stores and quit.
        pending.lock().unwrap().clear();
        finish(&mut child);
        let _ = reader.join();
        if quitting {
            return;
        }
        failures = if start.elapsed().as_secs() > 60 {
            0
        } else {
            failures + 1
        };
        let _ = events.send(json!({"event":"stopped","permanent": failures>=3}));
        if failures >= 3 {
            return;
        }
        thread::sleep(Duration::from_millis(200 * (failures + 1)));
    }
}

fn finish(child: &mut Child) {
    let start = Instant::now();
    while matches!(child.try_wait(), Ok(None)) {
        if start.elapsed().as_secs() >= 3 {
            let _ = child.kill();
            let _ = child.wait();
            break;
        }
        thread::sleep(Duration::from_millis(15));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn unused_torrent_engine_does_not_launch() {
        let tmp = tempfile::tempdir().unwrap();
        let host = Process::launch(&tmp.path().join("absent"), tmp.path(), tmp.path(), true);
        assert!(matches!(
            host.events.recv_timeout(Duration::from_millis(100)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ));
        assert!(host.client.ask("ping", Value::Null).is_err());
        assert_eq!(host.events.recv().unwrap()["event"], "log");
    }

    #[test]
    fn missing_core_fails_requests_promptly() {
        let tmp = tempfile::tempdir().unwrap();
        let host = Process::launch(&tmp.path().join("absent"), tmp.path(), tmp.path(), false);
        assert!(host.client.ask("ping", Value::Null).is_err());
    }

    #[test]
    #[ignore = "requires TUFF_CORE pointing at a built Swift executable"]
    fn swift_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let launch = || {
            Process::launch(
                &Process::executable(),
                dir.path(),
                &dir.path().join("Cache"),
                false,
            )
        };
        let params =
            json!({"profile":uuid::Uuid::new_v4(),"url":"https://example.org/","title":"🐦\nLine"});
        {
            let host = launch();
            let event = host.events.recv_timeout(Duration::from_secs(20)).unwrap();
            assert_eq!(event["event"], "ready", "{event}");
            let client = host.client.clone();
            let ping = thread::spawn(move || client.ask("ping", json!({})));
            let added = host.client.ask("bookmarks.add", params.clone()).unwrap();
            assert_eq!(added["url"], params["url"]);
            assert_eq!(ping.join().unwrap().unwrap(), "pong");
            assert!(host.client.ask("unknown", json!({})).is_err());
            host.client.tell("host.save", json!({}));
        }
        let host = launch();
        let saved = host.client.ask("bookmarks.find", params.clone()).unwrap();
        assert_eq!(saved["title"], params["title"]);
    }
}
