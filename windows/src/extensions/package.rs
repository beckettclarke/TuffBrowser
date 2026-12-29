//! A Chromium result is accepted only when the CRX3 proof, extension ID and ZIP all
//! agree. Local extensions get a separate identity even if they supply a key.
use super::Result;
use base64::{Engine, engine::general_purpose::STANDARD};
use p256::{
    ecdsa::{Signature, VerifyingKey, signature::hazmat::PrehashVerifier},
    elliptic_curve::rand_core::OsRng,
    pkcs8::{DecodePublicKey, EncodePublicKey},
};
use rsa::{RsaPublicKey, pkcs1v15::Pkcs1v15Sign};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{self, Cursor, Read},
    path::Path,
    time::Duration,
};
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
use url::Url;

pub(super) const DOWNLOAD: u64 = 128 << 20;
const BAD_CRX: &str = "The extension’s signature or ID doesn’t match the package.";

pub(super) fn valid_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| (b'a'..=b'p').contains(&b))
}

fn letters(bytes: &[u8]) -> String {
    bytes
        .iter()
        .flat_map(|&b| [char::from(b'a' + (b >> 4)), char::from(b'a' + (b & 15))])
        .collect()
}

pub(super) fn id(key: &str) -> Result<String> {
    Ok(letters(&Sha256::digest(STANDARD.decode(key)?)[..16]))
}

pub(super) fn new_key() -> Result<String> {
    let key = p256::SecretKey::random(&mut OsRng).public_key();
    Ok(STANDARD.encode(key.to_public_key_der()?.as_bytes()))
}

pub(super) fn store(input: &str) -> Option<(&'static str, String)> {
    let input = input.trim();
    if valid_id(input) {
        return Some(("chrome", input.into()));
    }
    let url = Url::parse(input).ok()?;
    if url.scheme() != "https" {
        return None;
    }
    let source = match url.host_str()? {
        "chromewebstore.google.com" => "chrome",
        "chrome.google.com" if url.path().starts_with("/webstore/") => "chrome",
        "microsoftedge.microsoft.com" if url.path().starts_with("/addons/") => "edge",
        "addons.mozilla.org" => return Some(("firefox", super::firefox::slug(&url)?)),
        _ => return None,
    };
    Some((
        source,
        url.path_segments()?.rfind(|s| valid_id(s))?.to_owned(),
    ))
}

pub(super) fn client(redirects: u32) -> ureq::Agent {
    ureq::Agent::config_builder()
        .max_redirects(redirects)
        .tls_config(
            TlsConfig::builder()
                .provider(TlsProvider::NativeTls)
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .https_only(true)
        .timeout_global(Some(Duration::from_secs(150)))
        .user_agent("Tuff")
        .build()
        .new_agent()
}

pub(super) fn fetch(url: &str, limit: u64) -> Result<Vec<u8>> {
    Ok(client(8)
        .get(url)
        .call()?
        .body_mut()
        .with_config()
        .limit(limit)
        .read_to_vec()?)
}

// Edge Add-ons advertises the plain HTTP delivery endpoint. The paired
// secure CDN serves the same signed object over HTTPS. Only translate that
// exact endpoint, leave TLS verification on and verify the CRX as usual.
fn edge_delivery(url: &str) -> Result<Vec<u8>> {
    let mut response = client(0).get(url).call()?;
    if !response.status().is_redirection() {
        return Ok(response
            .body_mut()
            .with_config()
            .limit(DOWNLOAD)
            .read_to_vec()?);
    }
    let location = response
        .headers()
        .get("location")
        .ok_or("Missing Edge download address.")?
        .to_str()?;
    if let Some(path) =
        location.strip_prefix("http://msedgeextensions.f.tlu.dl.delivery.mp.microsoft.com/")
    {
        return fetch(
            &format!("https://msedgeextensions.sf.tlu.dl.delivery.mp.microsoft.com/{path}"),
            DOWNLOAD,
        );
    }
    fetch(location, DOWNLOAD)
}

fn store_url(source: &str, id: &str, major: u32, installed: Option<&str>) -> Result<Url> {
    if !valid_id(id) {
        return Err(BAD_CRX.into());
    }
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86-64"
    };
    let response = if installed.is_some() {
        "updatecheck"
    } else {
        "redirect"
    };
    let mut url = match source {
        "chrome" => Url::parse(&format!(
            "https://clients2.google.com/service/update2/crx?response={response}&os=win&arch={arch}&os_arch={arch}&prod=chromecrx&prodchannel=stable&prodversion={major}.0.0.0&lang=en-US&acceptformat=crx3"
        ))?,
        "edge" => Url::parse(&format!(
            "https://edge.microsoft.com/extensionwebstorebase/v1/crx?response={response}&prod=chromiumcrx&prodchannel="
        ))?,
        _ => return Err("Unknown extension store.".into()),
    };
    let about = if let Some(version) = installed {
        format!("id={id}&v={version}&installsource=ondemand&uc")
    } else {
        format!("id={id}&installsource=ondemand&uc")
    };
    url.query_pairs_mut().append_pair("x", &about);
    Ok(url)
}

pub(super) fn available(source: &str, id: &str, major: u32, installed: &str) -> Result<bool> {
    let url = store_url(source, id, major, Some(installed))?;
    let xml = fetch(url.as_str(), 1 << 20)?;
    // The advertisement is just a hint. Fetch through the normal store
    // endpoint, verify the signature and compare the actual manifest again.
    let pattern = regex::Regex::new(r#"<updatecheck\b[^>]*\sversion="([0-9.]+)""#)?;
    Ok(pattern
        .captures(std::str::from_utf8(&xml)?)
        .is_some_and(|m| newer(&m[1], installed)))
}

pub(super) fn newer(version: &str, than: &str) -> bool {
    fn parts(v: &str) -> Option<[u16; 4]> {
        let mut result = [0; 4];
        for (i, part) in v.split('.').enumerate() {
            *result.get_mut(i)? = part.parse().ok()?;
        }
        Some(result)
    }
    matches!((parts(version),parts(than)),(Some(a),Some(b)) if a > b)
}

pub(super) fn from_store(source: &str, id: &str, major: u32, folder: &Path) -> Result<String> {
    let url = store_url(source, id, major, None)?;
    let data = if source == "edge" {
        edge_delivery(url.as_str())?
    } else {
        fetch(url.as_str(), DOWNLOAD)?
    };
    let (zip, key) = signed(&data, Some(id)).ok_or(BAD_CRX)?;
    unzip(zip, folder)?;
    Ok(STANDARD.encode(key))
}

// CRX3 uses only length-delimited fields for the header, signed ID and proofs.
fn fields(mut bytes: &[u8]) -> Option<Vec<(u32, &[u8])>> {
    fn number(bytes: &mut &[u8]) -> Option<u32> {
        let mut n = 0;
        for shift in (0..32).step_by(7) {
            let b = bytes.split_off_first()?;
            if shift == 28 && *b > 15 {
                return None;
            }
            n |= u32::from(b & 127) << shift;
            if *b < 128 {
                return Some(n);
            }
        }
        None
    }
    let mut result = Vec::new();
    while !bytes.is_empty() {
        let tag = number(&mut bytes)?;
        if tag & 7 != 2 || result.len() > 256 {
            return None;
        }
        let len = number(&mut bytes)? as usize;
        result.push((tag >> 3, bytes.split_off(..len)?));
    }
    Some(result)
}

fn field<'a>(fields: &[(u32, &'a [u8])], tag: u32) -> Option<&'a [u8]> {
    let mut matches = fields.iter().filter(|f| f.0 == tag);
    let value = matches.next()?.1;
    matches.next().is_none().then_some(value)
}

fn signed<'a>(data: &'a [u8], expected: Option<&str>) -> Option<(&'a [u8], &'a [u8])> {
    let data = data.strip_prefix(b"Cr24\x03\0\0\0")?;
    let len = u32::from_le_bytes(data.get(..4)?.try_into().ok()?) as usize;
    let (header, zip) = data[4..].split_at_checked(len)?;
    if len > 1 << 20 || !zip.starts_with(b"PK") {
        return None;
    }
    let proofs = fields(header)?;
    let signed = field(&proofs, 10000)?;
    let crx_id = field(&fields(signed)?, 1)?;
    if crx_id.len() != 16 || expected.is_some_and(|id| id != letters(crx_id)) {
        return None;
    }
    let digest = Sha256::new()
        .chain_update(b"CRX3 SignedData\0")
        .chain_update((signed.len() as u32).to_le_bytes())
        .chain_update(signed)
        .chain_update(zip)
        .finalize();
    for (kind, proof) in proofs {
        if !matches!(kind, 2 | 3) {
            continue;
        }
        let proof = fields(proof)?;
        let key = field(&proof, 1)?;
        if &Sha256::digest(key)[..16] != crx_id {
            continue;
        }
        let signature = field(&proof, 2)?;
        let ok = if kind == 2 {
            RsaPublicKey::from_public_key_der(key)
                .ok()?
                .verify(Pkcs1v15Sign::new::<Sha256>(), &digest, signature)
                .is_ok()
        } else {
            VerifyingKey::from_public_key_der(key)
                .ok()?
                .verify_prehash(&digest, &Signature::from_der(signature).ok()?)
                .is_ok()
        };
        if ok {
            return Some((zip, key));
        }
    }
    None
}

pub(super) fn local(path: &Path, folder: &Path) -> Result<()> {
    if path.is_dir() {
        if !path.join("manifest.json").is_file() {
            return Err("Choose a folder containing manifest.json.".into());
        }
        if folder.canonicalize()?.starts_with(path.canonicalize()?) {
            return Err("Choose just the extension’s folder.".into());
        }
        return copy_tree(path, folder, &mut Budget::default(), 0);
    }
    let mut data = Vec::new();
    File::open(path)?
        .take(DOWNLOAD + 1)
        .read_to_end(&mut data)?;
    if data.len() as u64 > DOWNLOAD {
        return Err("This extension is too large.".into());
    }
    let zip = if data.starts_with(b"Cr24") {
        signed(&data, None).ok_or(BAD_CRX)?.0
    } else {
        &data
    };
    unzip(zip, folder)
}

#[derive(Default)]
struct Budget {
    files: usize,
    bytes: u64,
}

impl Budget {
    fn count(&mut self) -> Result<()> {
        self.files += 1;
        if self.files > 30000 {
            return Err("This extension has too many files.".into());
        }
        Ok(())
    }

    fn write(&mut self, from: impl Read, to: &Path) -> Result<()> {
        const MAX: u64 = 512 << 20;
        let mut file = File::create_new(to)?;
        self.bytes += io::copy(&mut from.take(MAX + 1 - self.bytes), &mut file)?;
        if self.bytes > MAX {
            return Err("The unpacked extension is too large.".into());
        }
        Ok(())
    }
}

pub(super) fn valid_name(part: &str) -> bool {
    let base = part
        .split('.')
        .next()
        .unwrap_or_default()
        .trim_end()
        .to_ascii_uppercase();
    !part.is_empty()
        && !part.ends_with([' ', '.'])
        && !part.contains(['\\', '/', ':', '\0'])
        && !matches!(
            base.as_str(),
            "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
        )
        && !["COM", "LPT"].iter().any(|p| {
            base.strip_prefix(p).is_some_and(|n| {
                n.len() == 1 && n.as_bytes()[0].is_ascii_digit() || matches!(n, "¹" | "²" | "³")
            })
        })
}

fn skip(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        ".git" | "node_modules" | "_metadata"
    )
}

fn copy_tree(source: &Path, out: &Path, budget: &mut Budget, depth: usize) -> Result<()> {
    if depth > 64 {
        return Err("The extension’s folders are nested too deeply.".into());
    }
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_str().ok_or("Invalid file name.")?;
        if skip(name) {
            continue;
        }
        budget.count()?;
        let kind = entry.file_type()?;
        if !valid_name(name) || (!kind.is_dir() && !kind.is_file()) {
            return Err("Choose a folder without links or special files.".into());
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            if entry.metadata()?.file_attributes() & 0x400 != 0 {
                return Err("Choose a folder without junctions or links.".into());
            }
        }
        let dest = out.join(name);
        if kind.is_dir() {
            fs::create_dir(&dest)?;
            copy_tree(&entry.path(), &dest, budget, depth + 1)?;
        } else {
            budget.write(File::open(entry.path())?, &dest)?;
        }
    }
    Ok(())
}

pub(super) fn unzip(data: &[u8], folder: &Path) -> Result<()> {
    let mut archive = zip::ZipArchive::new(Cursor::new(data))?;
    let mut budget = Budget::default();
    for i in 0..archive.len() {
        budget.count()?;
        let mut file = archive.by_index(i)?;
        let name = file.name().strip_suffix('/').unwrap_or(file.name());
        if file.enclosed_name().is_none() || file.is_symlink() || !name.split('/').all(valid_name) {
            return Err("This package contains an unsafe file name or link.".into());
        }
        if name.split('/').next().is_some_and(skip) {
            continue;
        }
        let path = folder.join(name);
        if file.is_dir() {
            fs::create_dir_all(&path)?;
        } else {
            fs::create_dir_all(path.parent().ok_or("Invalid file name.")?)?;
            budget.write(&mut file, &path)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::{SigningKey, signature::Signer};

    fn field(n: u32, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        for mut value in [(n << 3) | 2, data.len() as u32] {
            while value >= 128 {
                out.push(value as u8 | 128);
                value >>= 7;
            }
            out.push(value as u8);
        }
        out.extend(data);
        out
    }

    #[test]
    fn verify_crx3_identity_and_contents_before_unpacking() {
        let signing = SigningKey::random(&mut OsRng);
        let key = signing.verifying_key().to_public_key_der().unwrap();
        let hash = Sha256::digest(key.as_bytes());
        let id = letters(&hash[..16]);
        let signed_header = field(1, &hash[..16]);
        let zip = b"PK example payload";
        let message = [
            b"CRX3 SignedData\0".as_slice(),
            &(signed_header.len() as u32).to_le_bytes(),
            &signed_header,
            zip,
        ]
        .concat();
        let signature: Signature = signing.sign(&message);
        let proof = [
            field(1, key.as_bytes()),
            field(2, signature.to_der().as_bytes()),
        ]
        .concat();
        let header = [field(3, &proof), field(10000, &signed_header)].concat();
        let mut data = [
            b"Cr24\x03\0\0\0".as_slice(),
            &(header.len() as u32).to_le_bytes(),
            &header,
            zip,
        ]
        .concat();
        assert_eq!(
            signed(&data, Some(&id)).unwrap(),
            (zip.as_slice(), key.as_bytes())
        );
        assert!(signed(&data, Some("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")).is_none());
        for length in (0..data.len()).step_by(7) {
            assert!(signed(&data[..length], None).is_none());
        }
        *data.last_mut().unwrap() ^= 1;
        assert!(signed(&data, Some(&id)).is_none());
    }
}
