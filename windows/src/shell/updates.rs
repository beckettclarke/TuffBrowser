//! Velopack checks and downloads run outside the state lock. Nothing from the
//! service request chooses an update feed, package path, or installer program.
use super::*;
use std::{
    path::PathBuf,
    sync::{Mutex, Once, OnceLock, mpsc},
    thread,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use velopack::{UpdateCheck, UpdateInfo, UpdateManager, UpdateOptions, sources};

const REPOSITORY: &str = "https://github.com/beckettclarke/TuffBrowser";
const CHANNEL: &str = if cfg!(target_arch = "aarch64") {
    "win-arm64"
} else {
    "win-x64"
};
const DAY: u64 = 86400;
static UPDATES: OnceLock<Result<Mutex<Updates>, String>> = OnceLock::new();

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn manager(nightly: bool) -> Option<UpdateManager> {
    let feed = std::env::var("TUFF_UPDATE_FEED")
        .ok()
        .filter(|s| !s.is_empty());
    if cfg!(test) || (trial() && feed.is_none()) {
        return None;
    }
    let source: Box<dyn sources::UpdateSource> = match feed {
        Some(url) => Box::new(sources::AutoSource::new(&url)),
        None => Box::new(sources::GithubSource::new(REPOSITORY, None, nightly)),
    };
    let options = UpdateOptions {
        ExplicitChannel: Some(CHANNEL.into()),
        ..Default::default()
    };
    UpdateManager::new_boxed(source, Some(options), None).ok()
}

#[derive(PartialEq, Eq, Debug)]
enum Phase {
    Idle,
    Checking,
    UpToDate,
    Available,
    Downloading,
    Ready,
    Installing,
    Failed(String),
}

struct Updates {
    file: PathBuf,
    prefs: Value,
    manager: Option<UpdateManager>,
    version: String,
    phase: Phase,
    found: Option<Box<UpdateInfo>>,
    progress: Option<mpsc::Receiver<i16>>,
    percent: i16,
    generation: u64,
    on_quit: bool,
    restart: bool,
    manual: bool,
}

fn state(data: &Path) -> Result<&'static Mutex<Updates>, String> {
    UPDATES
        .get_or_init(|| Updates::new(data).map(Mutex::new))
        .as_ref()
        .map_err(Clone::clone)
}

impl Updates {
    fn new(data: &Path) -> Result<Self, String> {
        let file = data.join("updates.json");
        let prefs = read(&file, json!({}))?;
        if !prefs.is_object() {
            return Err("Invalid update preferences.".into());
        }
        let mut manager = manager(prefs["nightly"] == true);
        let version = manager
            .as_ref()
            .map(UpdateManager::get_current_version_as_string)
            .unwrap_or_else(|| env!("TUFF_VERSION").to_owned());
        if prefs["nightly"].is_null() && version.contains("nightly") {
            manager = self::manager(true);
        }
        Ok(Self {
            file,
            prefs,
            manager,
            version,
            phase: Phase::Idle,
            found: None,
            progress: None,
            percent: 0,
            generation: 0,
            on_quit: false,
            restart: false,
            manual: false,
        })
    }

    fn nightly(&self) -> bool {
        self.prefs["nightly"]
            .as_bool()
            .unwrap_or_else(|| self.version.contains("nightly"))
    }

    fn due(&self, time: u64) -> bool {
        if self.prefs["automatic"] == false
            || self.on_quit
            || !matches!(self.phase, Phase::Idle | Phase::UpToDate | Phase::Failed(_))
        {
            return false;
        }
        self.prefs["lastCheck"]
            .as_u64()
            .is_none_or(|last| last > time || time - last >= DAY)
    }

    fn status(&mut self) -> Value {
        if let Some(rx) = &self.progress
            && let Some(value) = rx.try_iter().last()
        {
            self.percent = value.clamp(0, 100);
        }
        let release = self.found.as_ref().map(|v| &v.TargetFullRelease);
        let version = release.map_or("", |r| r.Version.as_str());
        let (phase, status) = match &self.phase {
            Phase::Idle if self.manager.is_none() => (
                "idle",
                "This copy wasn’t installed with Tuff’s installer, so it can’t update itself."
                    .into(),
            ),
            Phase::Idle => (
                "idle",
                if self.prefs["lastCheck"].is_number() {
                    "No updates pending."
                } else {
                    "Not checked yet."
                }
                .into(),
            ),
            Phase::Checking => ("checking", "Checking for updates…".into()),
            Phase::UpToDate => ("upToDate", "Tuff is up to date.".into()),
            Phase::Available => ("available", format!("Version {version} is available.")),
            Phase::Downloading => ("downloading", format!("Downloading version {version}…")),
            Phase::Ready if self.on_quit => (
                "ready",
                format!("Version {version} will install when you quit Tuff."),
            ),
            Phase::Ready => ("ready", format!("Version {version} is ready to install.")),
            Phase::Installing => ("installing", format!("Installing version {version}…")),
            Phase::Failed(message) => ("failed", message.clone()),
        };
        json!({"installed":self.manager.is_some(),"version":self.version,"phase":phase,"status":status,
            "automatic":self.prefs["automatic"]!=false,"nightly":self.nightly(),"lastCheck":self.prefs["lastCheck"],
            "progress":self.percent,"onQuit":self.on_quit,"restart":self.restart,
            "release":release.map(|r|json!({"version":r.Version,"size":r.Size,"notes":r.NotesMarkdown}))})
    }

    fn persist(&mut self, prefs: Value) -> Result<(), String> {
        save(&self.file, &prefs)?;
        self.prefs = prefs;
        Ok(())
    }

    fn configure(&mut self, params: &Value) -> Result<(), String> {
        let mut prefs = self.prefs.clone();
        if let Some(on) = params["automatic"].as_bool() {
            prefs["automatic"] = json!(on);
        }
        let switching = params["nightly"]
            .as_bool()
            .filter(|nightly| *nightly != self.nightly());
        if let Some(nightly) = switching {
            if matches!(self.phase, Phase::Downloading | Phase::Installing) {
                return Err("Finish the current update before switching channels.".into());
            }
            prefs["nightly"] = json!(nightly);
            prefs["lastCheck"] = Value::Null;
        }
        self.persist(prefs)?;
        if let Some(nightly) = switching {
            self.clear();
            self.manager = manager(nightly);
        }
        Ok(())
    }

    fn clear(&mut self) {
        self.generation += 1;
        self.found = None;
        self.progress = None;
        self.percent = 0;
        self.phase = Phase::Idle;
        self.on_quit = false;
        self.restart = false;
    }

    fn check(&mut self, shared: &'static Mutex<Self>, manual: bool) {
        if !manual && !self.due(now()) {
            return;
        }
        if self.phase == Phase::Checking {
            self.manual |= manual;
            return;
        }
        if !matches!(self.phase, Phase::Idle | Phase::UpToDate | Phase::Failed(_)) {
            return;
        }
        let Some(manager) = self.manager.clone() else {
            if manual {
                self.phase = Phase::Failed(
                    "This copy wasn’t installed with Tuff’s installer, so it can’t update itself."
                        .into(),
                );
            }
            return;
        };
        self.clear();
        self.manual = manual;
        self.phase = Phase::Checking;
        let generation = self.generation;
        thread::spawn(move || {
            let result = manager.check_for_updates();
            let Ok(mut state) = shared.lock() else { return };
            if state.generation != generation {
                return;
            }
            state.checked(result);
        });
    }

    fn checked(&mut self, result: Result<UpdateCheck, velopack::Error>) {
        let result = match result {
            Ok(result) => result,
            Err(e) => {
                self.phase = if self.manual {
                    Phase::Failed(format!("Couldn’t check for updates. {e}"))
                } else {
                    Phase::Idle
                };
                return;
            }
        };
        let mut prefs = self.prefs.clone();
        prefs["lastCheck"] = json!(now());
        if let Err(e) = self.persist(prefs) {
            self.phase = Phase::Failed(e);
            return;
        }
        if let UpdateCheck::UpdateAvailable(info) = result
            && (self.manual || self.prefs["skipped"] != info.TargetFullRelease.Version)
        {
            self.found = Some(info);
            self.phase = Phase::Available;
        } else {
            self.phase = if self.manual {
                Phase::UpToDate
            } else {
                Phase::Idle
            };
        }
    }

    fn download(&mut self, shared: &'static Mutex<Self>) -> Result<(), String> {
        if self.phase != Phase::Available {
            return Err("Check for an update first.".into());
        }
        let manager = self.manager.clone().ok_or("Tuff isn’t installed.")?;
        let found = self.found.clone().ok_or("No update available.")?;
        let (tx, rx) = mpsc::channel();
        self.phase = Phase::Downloading;
        self.progress = Some(rx);
        self.percent = 0;
        self.generation += 1;
        let generation = self.generation;
        thread::spawn(move || {
            let result = manager.download_updates(&found, Some(tx));
            let Ok(mut state) = shared.lock() else { return };
            if state.generation != generation {
                return;
            }
            state.progress = None;
            match result {
                Ok(()) => {
                    state.percent = 100;
                    state.phase = Phase::Ready;
                }
                Err(e) => state.phase = Phase::Failed(format!("Update failed. {e}")),
            }
        });
        Ok(())
    }

    fn cancel(&mut self) {
        // Velopack's Rust API has no transport cancellation. A late completion
        // may populate its cache but must never schedule an installation.
        if self.phase == Phase::Downloading {
            self.generation += 1;
            self.progress = None;
            self.percent = 0;
            self.phase = Phase::Available;
        } else if self.phase != Phase::Installing {
            self.clear();
        }
    }

    fn schedule(&mut self, restart: bool) -> Result<(), String> {
        if self.phase != Phase::Ready || self.found.is_none() {
            return Err("Download the update first.".into());
        }
        self.on_quit = true;
        self.restart = restart;
        Ok(())
    }
}

pub(super) fn start(data: &Path) {
    static TIMER: Once = Once::new();
    let Ok(shared) = state(data) else { return };
    if !shared.lock().is_ok_and(|s| s.manager.is_some()) {
        return;
    }
    TIMER.call_once(|| {
        thread::spawn(move || {
            thread::sleep(Duration::from_secs(3));
            loop {
                if let Ok(mut state) = shared.lock() {
                    state.check(shared, false);
                }
                thread::sleep(Duration::from_secs(30 * 60));
            }
        });
    });
}

pub(super) fn service(data: &Path, method: &str, params: &Value) -> Answer {
    let shared = state(data)?;
    let mut state = shared.lock().map_err(error)?;
    match method {
        "updates.status" => {}
        "updates.check" => state.check(shared, true),
        "updates.set" => {
            state.configure(params)?;
            state.check(shared, false);
        }
        "updates.download" => state.download(shared)?,
        "updates.cancel" => state.cancel(),
        "updates.skip" => {
            if state.phase != Phase::Available {
                return Err("No update available.".into());
            }
            let mut prefs = state.prefs.clone();
            prefs["skipped"] = json!(
                state
                    .found
                    .as_ref()
                    .ok_or("No release.")?
                    .TargetFullRelease
                    .Version
            );
            state.persist(prefs)?;
            state.clear();
        }
        "updates.later" => state.schedule(false)?,
        "updates.restart" => state.schedule(true)?,
        _ => return Err(format!("Unsupported update method: {method}")),
    }
    Ok(state.status())
}

/// The host has finished all close prompts and committed to exiting. Only a
/// verified download explicitly queued by the user can get here.
pub fn quitting() {
    if cfg!(test) {
        return;
    }
    let Some(Ok(shared)) = UPDATES.get() else {
        return;
    };
    let Ok(mut state) = shared.lock() else { return };
    if !state.on_quit || state.phase != Phase::Ready {
        return;
    }
    let (Some(manager), Some(found)) = (&state.manager, &state.found) else {
        return;
    };
    match manager.wait_exit_then_apply_updates(
        found.as_ref(),
        !state.restart,
        state.restart,
        Vec::<String>::new(),
    ) {
        Ok(()) => {
            state.on_quit = false;
            state.phase = Phase::Installing;
        }
        Err(e) => {
            eprintln!("Couldn’t apply the Tuff update: {e}");
            state.phase = Phase::Failed(error(e));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn release() -> UpdateCheck {
        let mut info = UpdateInfo::default();
        info.TargetFullRelease.Version = "2.1.0".into();
        UpdateCheck::UpdateAvailable(Box::new(info))
    }
    #[test]
    fn skipped_builds_still_appear_on_manual_checks() {
        let temp = tempfile::tempdir().unwrap();
        let mut state = Updates::new(temp.path()).unwrap();
        state.prefs = json!({"skipped":"2.1.0","lastCheck":1000});
        assert!(!state.due(1000 + DAY - 1));
        assert!(state.due(1000 + DAY));
        state.checked(Ok(release()));
        assert_eq!(state.phase, Phase::Idle);
        state.manual = true;
        state.checked(Ok(release()));
        assert_eq!(state.phase, Phase::Available);
        assert!(state.schedule(true).is_err());
        state.phase = Phase::Ready;
        state.schedule(false).unwrap();
        assert!(state.on_quit && !state.restart);
        state.cancel();
        assert!(!state.on_quit);
    }
    #[test]
    fn cancelling_invalidates_late_downloads_and_resets_progress() {
        let temp = tempfile::tempdir().unwrap();
        let mut state = Updates::new(temp.path()).unwrap();
        state.checked(Ok(release()));
        let generation = state.generation;
        let (tx, rx) = mpsc::channel();
        state.progress = Some(rx);
        state.phase = Phase::Downloading;
        tx.send(76).unwrap();
        assert_eq!(state.status()["progress"], 76);
        state.cancel();
        assert_ne!(state.generation, generation);
        assert_eq!(state.status()["progress"], 0);
        assert_eq!(state.phase, Phase::Available);
        assert!(state.schedule(false).is_err());
    }

    #[test]
    fn preferences_survive_relaunch() {
        let temp = tempfile::tempdir().unwrap();
        let mut state = Updates::new(temp.path()).unwrap();
        state
            .configure(&json!({"automatic":false,"nightly":true}))
            .unwrap();
        let state = Updates::new(temp.path()).unwrap();
        assert!(state.nightly() && !state.due(now()));
    }
}
