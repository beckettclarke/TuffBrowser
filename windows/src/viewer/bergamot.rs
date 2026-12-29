//! Mozilla Remote Settings and the same Languages directory as earlier Windows
//! builds. No page URL or text is needed to look up or download a language.
use super::{
    files::{self, Result, error},
    requests,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};

const RECORDS: &str = "https://firefox.settings.services.mozilla.com/v1/buckets/main/collections/translations-models/records";
const CDN: &str = "https://firefox-settings-attachments.cdn.mozilla.net/";
const WEEK: Duration = Duration::from_secs(7 * 86400);
static DOWNLOAD: Mutex<()> = Mutex::new(());

pub(super) fn client(seconds: u64) -> ureq::Agent {
    ureq::Agent::config_builder()
        .tls_config(
            TlsConfig::builder()
                .provider(TlsProvider::NativeTls)
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .https_only(true)
        .max_redirects(0)
        .timeout_global(Some(Duration::from_secs(seconds)))
        .build()
        .new_agent()
}

fn fetch(client: &ureq::Agent, address: &str) -> Result<ureq::Body> {
    let response = client.get(address).call().map_err(error)?;
    if !response.status().is_success() {
        return Err("Mozilla couldn’t provide this language".into());
    }
    Ok(response.into_body())
}

struct File {
    location: String,
    hash: String,
    size: u64,
}

impl File {
    fn parse(record: &Value) -> Option<Self> {
        let attachment = &record["attachment"];
        let location = attachment["location"].as_str()?;
        let hash = attachment["hash"].as_str()?;
        let size = attachment["size"].as_u64()?;
        if !location.starts_with("main-workspace/translations-models/")
            || !location
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"._-/".contains(&c))
            || location.contains("..")
            || hash.len() != 64
            || !hash.bytes().all(|c| c.is_ascii_hexdigit())
            || !(1..=128 << 20).contains(&size)
        {
            return None;
        }
        Some(Self {
            location: location.into(),
            hash: hash.into(),
            size,
        })
    }

    // Stream the model into a temporary file beside its final path. A failed
    // download never replaces an earlier copy or leaves a usable partial file.
    fn install(
        &self,
        path: &Path,
        mut body: impl Read,
        cancelled: &impl Fn() -> bool,
    ) -> Result<()> {
        let mut temp =
            tempfile::NamedTempFile::new_in(path.parent().ok_or("Missing language folder")?)
                .map_err(error)?;
        let mut hash = Sha256::new();
        let mut buf = [0; 64 * 1024];
        let mut total = 0;
        loop {
            if cancelled() {
                return Err("Download cancelled".into());
            }
            let n = body.read(&mut buf).map_err(error)?;
            if n == 0 {
                break;
            }
            total += n as u64;
            if total > self.size {
                return Err("Unexpected language file size".into());
            }
            hash.update(&buf[..n]);
            temp.write_all(&buf[..n]).map_err(error)?;
        }
        if total != self.size || !format!("{:x}", hash.finalize()).eq_ignore_ascii_case(&self.hash)
        {
            return Err("The downloaded language didn’t match Mozilla’s file".into());
        }
        temp.persist(path).map_err(error)?;
        Ok(())
    }

    fn installed(&self, path: &Path) -> bool {
        let Ok(mut file) = fs::File::open(path) else {
            return false;
        };
        let mut hash = Sha256::new();
        file.metadata().is_ok_and(|m| m.len() == self.size)
            && std::io::copy(&mut file, &mut hash).is_ok_and(|n| n == self.size)
            && format!("{:x}", hash.finalize()).eq_ignore_ascii_case(&self.hash)
    }
}

pub(super) struct Pack {
    from: String,
    to: String,
    name: String,
    precision: &'static str,
    files: BTreeMap<String, File>,
}

fn version(s: &str) -> Option<Vec<u32>> {
    if !s.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
        return None;
    }
    let parts = s
        .split('.')
        .map(str::parse)
        .collect::<std::result::Result<Vec<u32>, _>>()
        .ok()?;
    ((2..=4).contains(&parts.len()) && parts[0] < 3).then_some(parts)
}

impl Pack {
    fn select(records: &[Value], from: &str, to: &str) -> Option<Self> {
        let mut versions = BTreeMap::new();
        for r in records {
            if r["fromLang"] != from || r["toLang"] != to {
                continue;
            }
            let filter = r["filter_expression"].as_str().unwrap_or_default();
            if !filter.is_empty()
                && (!filter.contains("OS != 'Android'") || filter.contains("channel =="))
            {
                continue;
            }
            let v = r["version"].as_str().unwrap_or_default();
            let Some(order) = version(v) else { continue };
            let kind = r["fileType"].as_str().unwrap_or_default();
            if !matches!(kind, "model" | "vocab" | "srcvocab" | "trgvocab" | "lex") {
                continue;
            }
            let Some(file) = File::parse(r) else { continue };
            let pack = versions.entry(order).or_insert_with(|| Self {
                from: from.into(),
                to: to.into(),
                name: format!("{from}-{to}-{v}"),
                precision: "int8shiftAlphaAll",
                files: BTreeMap::new(),
            });
            if pack.files.contains_key(kind) {
                continue;
            }
            if kind == "model"
                && r["name"]
                    .as_str()
                    .is_some_and(|n| n.ends_with("intgemm8.bin"))
            {
                pack.precision = "int8shiftAll";
            }
            pack.files.insert(kind.into(), file);
        }
        versions.into_values().rev().find(|pack| {
            let has = |k: &str| pack.files.contains_key(k);
            has("model") && (has("vocab") || (has("srcvocab") && has("trgvocab")))
        })
    }

    fn load(&self) -> String {
        let urls: BTreeMap<_, _> = self
            .files
            .keys()
            .map(|kind| {
                (
                    kind,
                    format!("https://languages.tuff.invalid/{}/{kind}.bin", self.name),
                )
            })
            .collect();
        format!(
            "load({},{},{},{},{})",
            json!(self.name),
            json!(self.from),
            json!(self.to),
            json!(urls),
            json!(self.precision)
        )
    }
}

pub(super) struct Plan {
    pub folder: PathBuf,
    pub missing: u64,
    packs: Vec<Pack>,
}

impl Plan {
    fn between(folder: &Path, data: &Value, from: &str, to: &str) -> Option<Self> {
        let records = data["data"].as_array()?;
        let mut packs = Vec::new();
        if from != "en" {
            packs.push(Pack::select(records, from, "en")?);
        }
        if to != "en" {
            packs.push(Pack::select(records, "en", to)?);
        }
        let mut missing = 0;
        for pack in &packs {
            let dir = folder.join(&pack.name);
            for (kind, file) in &pack.files {
                if !file.installed(&dir.join(format!("{kind}.bin"))) {
                    missing += file.size;
                }
            }
        }
        Some(Self {
            folder: folder.into(),
            missing,
            packs,
        })
    }

    pub fn find(folder: &Path, from: &str, to: &str) -> Option<Self> {
        let from = requests::model_language(from)?;
        let to = requests::model_language(to)?;
        if !folder.is_absolute() || from == to {
            return None;
        }
        let index = folder.join("models.json");
        let saved: Option<Value> = fs::read(&index)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok());
        let old = saved
            .as_ref()
            .and_then(|data| Self::between(folder, data, &from, &to));
        // A working offline translation should never wait for a network request.
        if old.as_ref().is_some_and(|plan| plan.missing == 0)
            || (saved.is_some()
                && index
                    .metadata()
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|t| t.elapsed().ok())
                    .is_some_and(|age| age < WEEK))
        {
            return old;
        }
        let refreshed = || {
            let bytes = fetch(&client(12), RECORDS)
                .ok()?
                .with_config()
                .limit(8 << 20)
                .read_to_vec()
                .ok()?;
            let data: Value = serde_json::from_slice(&bytes).ok()?;
            if data["data"].as_array()?.is_empty() {
                return None;
            }
            fs::create_dir_all(folder).ok()?;
            files::save(&index, &bytes).ok()?;
            Some(Self::between(folder, &data, &from, &to))
        };
        refreshed().unwrap_or(old)
    }

    pub fn download(&self, cancelled: impl Fn() -> bool) -> Result<()> {
        let _turn = DOWNLOAD.lock().map_err(error)?;
        let client = client(300);
        for pack in &self.packs {
            let dir = self.folder.join(&pack.name);
            fs::create_dir_all(&dir).map_err(error)?;
            for (kind, file) in &pack.files {
                if cancelled() {
                    return Err("Download cancelled".into());
                }
                let path = dir.join(format!("{kind}.bin"));
                if file.installed(&path) {
                    continue;
                }
                let mut body = fetch(&client, &format!("{CDN}{}", file.location))?;
                file.install(&path, body.as_reader(), &cancelled)?;
            }
        }
        Ok(())
    }

    pub fn load(&self) -> String {
        let steps: Vec<_> = self.packs.iter().map(Pack::load).collect();
        format!("(async()=>{{return await {}}})()", steps.join(" && await "))
    }

    pub fn translate(&self, texts: &[&str]) -> String {
        let names: Vec<_> = self.packs.iter().map(|p| &p.name).collect();
        format!("translate({},{})", json!(names), json!(texts))
    }
}

#[derive(Debug, PartialEq)]
pub(super) enum Choice {
    Offline,
    Google,
}

/// None requires a fresh decision for this page. In private windows even a
/// saved preference for Google cannot authorize sending the page's text.
pub(super) fn choice(missing: Option<u64>, fallback: &str, private: bool) -> Option<Choice> {
    match (missing, fallback, private) {
        (Some(0), _, _) | (Some(_), "download", _) => Some(Choice::Offline),
        (_, "google", false) => Some(Choice::Google),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(from: &str, to: &str, version: &str, kind: &str) -> Value {
        json!({
            "fromLang":from,"toLang":to,"version":version,"fileType":kind,
            "name":format!("{kind}.{from}{to}.intgemm.alphas.bin"),
            "attachment":{
                "location":format!("main-workspace/translations-models/{kind}.bin"),
                "hash":format!("{:x}",Sha256::digest(kind.as_bytes())),
                "size":kind.len(),
            }
        })
    }

    #[test]
    fn newest_complete_desktop_pack() {
        let mut rows = Vec::new();
        for kind in ["model", "vocab", "lex"] {
            for v in ["1.0", "2.1", "2.10", "2.11a1", "3.0", "../../2.12"] {
                rows.push(record("fr", "en", v, kind));
            }
            let mut mobile = record("fr", "en", "2.12", kind);
            mobile["filter_expression"] = json!("env.appinfo.OS == 'Android'");
            rows.push(mobile);
        }
        rows.push(record("fr", "en", "2.11", "model"));
        let pack = Pack::select(&rows, "fr", "en").unwrap();
        assert_eq!(pack.name, "fr-en-2.10");
        assert_eq!(pack.precision, "int8shiftAlphaAll");
        assert_eq!(pack.files.len(), 3);
        assert!(Pack::select(&rows, "en", "fr").is_none());
    }

    #[test]
    fn cached_pivot_has_two_ordered_models_and_verifies_each_file() {
        let dir = tempfile::tempdir().unwrap();
        let mut rows = Vec::new();
        for kind in ["model", "srcvocab", "trgvocab"] {
            let mut r = record("ja", "en", "2.0", kind);
            r["filter_expression"] =
                json!("env.appinfo.OS != 'Android' || env.channel != 'release'");
            r["name"] = json!("model.jaen.intgemm8.bin");
            rows.push(r);
        }
        for kind in ["model", "vocab"] {
            rows.push(record("en", "de", "2.0", kind));
        }
        let data = json!({"data":rows});
        fs::write(dir.path().join("models.json"), data.to_string()).unwrap();
        let find = || Plan::find(dir.path(), "ja-JP", "de-DE").unwrap();
        let plan = find();
        assert_eq!(plan.missing, 31);
        assert!(plan.load().contains("int8shiftAll"));
        assert!(
            plan.load()
                .contains("https://languages.tuff.invalid/ja-en-2.0/trgvocab.bin")
        );
        assert_eq!(
            plan.translate(&["こんにちは"]),
            r#"translate(["ja-en-2.0","en-de-2.0"],["こんにちは"])"#
        );
        assert!(Plan::find(dir.path(), "de", "ja").is_none());
        for pack in plan.packs {
            let path = dir.path().join(&pack.name);
            fs::create_dir(&path).unwrap();
            for kind in pack.files.keys() {
                fs::write(path.join(format!("{kind}.bin")), kind).unwrap();
            }
        }
        assert_eq!(find().missing, 0);
        fs::write(dir.path().join("ja-en-2.0/model.bin"), "wrong").unwrap();
        assert_eq!(find().missing, 5);
    }

    #[test]
    fn interrupted_or_altered_download_never_replaces_the_destination() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("model.bin");
        let file = File::parse(&record("fr", "en", "2.0", "model")).unwrap();
        fs::write(&path, "first").unwrap();
        for bytes in ["mode", "other", "longer"] {
            assert!(file.install(&path, bytes.as_bytes(), &|| false).is_err());
        }
        assert!(file.install(&path, "model".as_bytes(), &|| true).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "first");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
        file.install(&path, "model".as_bytes(), &|| false).unwrap();
        assert!(file.installed(&path));
    }

    #[test]
    fn private_translation_never_uses_saved_google_consent() {
        assert_eq!(choice(Some(0), "google", false), Some(Choice::Offline));
        assert_eq!(choice(Some(42), "download", true), Some(Choice::Offline));
        assert_eq!(choice(None, "download", false), None);
        assert_eq!(choice(None, "google", false), Some(Choice::Google));
        for missing in [None, Some(42)] {
            assert_eq!(choice(missing, "google", true), None);
            assert_eq!(choice(missing, "ask", false), None);
        }
    }

    #[test]
    fn mozilla_language_tags() {
        for (tag, code) in [
            ("zh-HK", "zh-Hant"),
            ("zh", "zh-Hans"),
            ("no", "nb"),
            ("iw", "he"),
            ("fil", "tl"),
            ("pt-BR", "pt"),
        ] {
            assert_eq!(requests::model_language(tag).as_deref(), Some(code));
        }
        for tag in ["und", "", "../en", "en&extra"] {
            assert!(requests::model_language(tag).is_none());
        }
    }
}
