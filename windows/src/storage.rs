use serde_json::{Value, json};
use std::{
    env,
    fs::{self, File},
    io::{self, Write},
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub struct Storage {
    pub data: PathBuf,
    pub cache: PathBuf,
    pub recovery: u8,
    pub restored: bool,
    pub fresh: bool,
    _lock: File,
}

pub fn save(path: &Path, value: &Value) -> io::Result<()> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap_or(Path::new(".")))?;
    serde_json::to_writer(&mut file, value)?;
    file.flush()?;
    file.persist(path).map_err(|e| e.error)?;
    Ok(())
}

fn read(path: &Path, session: bool) -> io::Result<Option<Value>> {
    let bytes = match fs::read(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        other => other?,
    };
    if let Ok(v) =
        serde_json::from_slice::<Value>(bytes.strip_prefix(&[239, 187, 191]).unwrap_or(&bytes))
        && v.is_object()
        && (!session
            || v["spaces"]
                .as_array()
                .is_some_and(|a| a.iter().any(Value::is_object)))
    {
        return Ok(Some(v));
    }
    // Refuse to start writing if the damaged original couldn't be preserved.
    fs::rename(
        path,
        path.with_extension(format!("unreadable-{}.json", Uuid::new_v4())),
    )?;
    Ok(None)
}

impl Storage {
    pub fn open(args: &[String], sender: Option<String>) -> io::Result<Option<Self>> {
        let (data, cache) =
            if let Some(dir) = env::var_os("TUFF_DATA_DIR").filter(|s| !s.is_empty()) {
                let data = std::path::absolute(dir)?;
                (data.clone(), data.join("Cache"))
            } else {
                let root = PathBuf::from(
                    env::var_os("LOCALAPPDATA")
                        .ok_or_else(|| io::Error::other("Missing LOCALAPPDATA"))?,
                )
                .join(if cfg!(debug_assertions) {
                    "Tuff (Debug)"
                } else {
                    "Tuff"
                });
                (root.join("Data"), root.join("Cache"))
            };
        Self::lock(data, cache, args, sender)
    }

    fn lock(
        data: PathBuf,
        cache: PathBuf,
        args: &[String],
        sender: Option<String>,
    ) -> io::Result<Option<Self>> {
        fs::create_dir_all(&data)?;
        let inbox = cache.join("Launch");
        fs::create_dir_all(&inbox)?;
        let lock = File::options()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(cache.join("instance"))?;
        match lock.try_lock() {
            Err(fs::TryLockError::WouldBlock) => {
                save(
                    &inbox.join(format!("{}.json", Uuid::new_v4())),
                    &json!({"args":args,"sender":sender}),
                )?;
                return Ok(None);
            }
            Err(fs::TryLockError::Error(e)) => return Err(e),
            Ok(()) => {}
        }
        let _ = fs::rename(cache.join("tuff.log"), cache.join("tuff.last.log"));
        Ok(Some(Self {
            data,
            cache,
            _lock: lock,
            recovery: 0,
            restored: false,
            fresh: false,
        }))
    }

    pub fn incoming(&self) -> Vec<Value> {
        let mut messages = vec![];
        for entry in fs::read_dir(self.cache.join("Launch"))
            .into_iter()
            .flatten()
            .flatten()
        {
            let path = entry.path();
            if path.extension().is_some_and(|e| e == "json")
                && let Ok(bytes) = fs::read(&path)
                && fs::remove_file(path).is_ok()
                && let Ok(message) = serde_json::from_slice(&bytes)
            {
                messages.push(message);
            }
        }
        messages
    }

    pub fn log(&self, text: &str) {
        if let Ok(mut file) = File::options()
            .append(true)
            .create(true)
            .open(self.cache.join("tuff.log"))
        {
            let _ = writeln!(
                file,
                "{} {text}",
                chrono::Local::now().format("%H:%M:%S%.3f")
            );
        }
    }

    pub fn load(&mut self) -> io::Result<(Value, Option<Value>)> {
        let mark = self.data.join("startup-in-progress");
        self.recovery = fs::read(&mark)
            .ok()
            .and_then(|b| b.first().copied())
            .unwrap_or(0)
            .min(3);
        fs::write(mark, [self.recovery + 1])?;
        let settings = read(&self.data.join("settings.json"), false)?.unwrap_or_else(|| json!({}));
        let file = self.data.join("session.json");
        let backup = self.data.join("session-backup.json");
        self.fresh = !file.exists() && !backup.exists();
        let mut session = None;
        if self.recovery < 3 {
            session = read(&file, true)?;
            if session.is_none() && !self.fresh {
                session = read(&backup, true)?;
                self.restored = true;
            } else if self.recovery < 2
                && let Some(value) = &session
            {
                save(&backup, value)?;
            }
        }
        Ok((settings, session))
    }

    pub fn finish(&self) {
        let _ = fs::remove_file(self.data.join("startup-in-progress"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recover_retaining_corrupt_session() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path();
        let mut store = Storage::lock(path.into(), path.join("cache"), &[], None)
            .unwrap()
            .unwrap();
        let session = json!({"spaces":[{"name":"A"}]});
        save(&path.join("session.json"), &session).unwrap();
        store.load().unwrap();
        fs::write(path.join("session.json"), "{bad").unwrap();
        assert_eq!(store.load().unwrap().1, Some(session));
        assert!(store.restored);
        assert!(
            fs::read_dir(path)
                .unwrap()
                .flatten()
                .any(|e| e.file_name().to_string_lossy().contains("unreadable"))
        );
        store.load().unwrap();
        assert_eq!(store.recovery, 2);
        assert_eq!(store.load().unwrap().1, None);
        store.finish();
        store.load().unwrap();
        assert_eq!(store.recovery, 0);
    }
    #[test]
    fn a_session_without_readable_spaces_cannot_replace_the_backup() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path();
        let mut store = Storage::lock(path.into(), path.join("cache"), &[], None)
            .unwrap()
            .unwrap();
        let good = json!({"spaces":[{"name":"Home","tabs":[{"url":"https://example.org"}]}]});
        let backup = path.join("session-backup.json");
        save(&backup, &good).unwrap();
        save(&path.join("session.json"), &json!({"spaces":[null,42]})).unwrap();
        assert_eq!(store.load().unwrap().1.as_ref(), Some(&good));
        assert!(store.restored);
        assert_eq!(read(&backup, true).unwrap(), Some(good));
    }

    #[test]
    fn launching_twice_forwards_exact_arguments_once() {
        let tmp = tempfile::tempdir().unwrap();
        let lock = |args: &[String]| {
            Storage::lock(tmp.path().into(), tmp.path().join("cache"), args, None).unwrap()
        };
        let first = lock(&[]).unwrap();
        let args = ["--open".to_string(), "a \"quoted\" path".into()];
        assert!(lock(&args).is_none());
        assert_eq!(first.incoming()[0]["args"], json!(args));
        assert!(first.incoming().is_empty());
    }
}
