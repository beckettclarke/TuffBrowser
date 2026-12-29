//! Only update an already approved, verified store extension automatically.
//! A changed permission, match, script scope or other capability goes through
//! the same manual review as adding it. Local files never update on their own.
use super::{Catalog, Entry, Review, Source, package};
use serde_json::Value;
use std::{
    sync::mpsc::{self, Receiver, TryRecvError},
    thread,
    time::{Duration, Instant},
};

const INTERVAL: Duration = Duration::from_secs(6 * 3600);

pub(super) struct Updates {
    enabled: bool,
    next: Instant,
    incoming: Option<Receiver<Review>>,
}

impl Updates {
    pub fn new() -> Self {
        Self {
            enabled: false,
            next: Instant::now() + Duration::from_secs(30),
            incoming: None,
        }
    }

    pub fn configure(&mut self, settings: &Value) {
        self.enabled = settings["general"]["autoUpdateExtensions"]
            .as_bool()
            .unwrap_or(true);
        if !self.enabled {
            self.incoming = None;
        }
    }

    pub fn next(&mut self, catalog: &Catalog, major: u32) -> Option<Review> {
        if !self.enabled {
            return None;
        }
        if let Some(rx) = &self.incoming {
            match rx.try_recv() {
                Ok(review) => {
                    // A removal, manual update or permission change may have
                    // happened while the store was answering.
                    let old = catalog.find(review.entry.id()).ok()?;
                    return eligible(old, &review.entry).then_some(review);
                }
                Err(TryRecvError::Empty) => return None,
                Err(TryRecvError::Disconnected) => self.incoming = None,
            }
        }
        if Instant::now() < self.next {
            return None;
        }
        self.next = Instant::now() + INTERVAL;
        let stores: Vec<_> = catalog
            .entries
            .iter()
            .filter_map(|entry| {
                if entry.error.is_some() || entry.record["enabled"] == false {
                    return None;
                }
                let source = Source::for_entry(entry).ok()?;
                if matches!(source, Source::Local(..) | Source::Pick(_))
                    || (entry.record["source"] == "firefox"
                        && !entry.record["storeGuid"].is_string())
                {
                    return None;
                }
                Some((source, entry.record["version"].as_str()?.to_owned()))
            })
            .collect();
        if stores.is_empty() {
            return None;
        }
        let root = catalog.root.clone();
        let (send, rx) = mpsc::sync_channel(1);
        self.incoming = Some(rx);
        thread::spawn(move || {
            for (source, version) in stores {
                if let Ok(Some(review)) = source.stage(&root, major, Some(&version))
                    && send.send(review).is_err()
                {
                    break;
                }
            }
        });
        None
    }
}

pub(super) fn eligible(old: &Entry, new: &Entry) -> bool {
    fn scope(manifest: &Value) -> Value {
        let mut m = manifest.clone();
        if let Some(fields) = m.as_object_mut() {
            for key in [
                "version",
                "version_name",
                "description",
                "icons",
                "name",
                "minimum_chrome_version",
                "update_url",
            ] {
                fields.remove(key);
            }
        }
        m
    }
    old.error.is_none()
        && old.record["enabled"] != false
        && match old.record["source"].as_str() {
            Some("chrome" | "edge") => true,
            Some("firefox") => {
                old.record["storeGuid"].is_string()
                    && old.record["storeGuid"] == new.record["storeGuid"]
                    && old.record["storeId"].is_string()
                    && old.record["storeId"] == new.record["storeId"]
            }
            _ => false,
        }
        && old.record["source"] == new.record["source"]
        && old.id() == new.id()
        && package::newer(
            new.record["version"].as_str().unwrap_or_default(),
            old.record["version"].as_str().unwrap_or_default(),
        )
        && scope(&old.manifest) == scope(&new.manifest)
}
