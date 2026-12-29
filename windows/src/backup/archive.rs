//! Format 1 is shared with the Mac. Encrypted files contain the magic, version,
//! salt, then CryptoKit's combined AES-GCM representation (nonce, ciphertext, tag).
use super::*;
use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{AeadInPlace, OsRng, rand_core::RngCore},
};
use std::io::{self, Cursor, Read, Seek, Write};
use tempfile::TempDir;
use zip::{ZipArchive, ZipWriter, write::SimpleFileOptions};

pub(super) const MAGIC: &[u8; 8] = b"TUFFBKUP";
const SALT: usize = MAGIC.len() + 1;
const NONCE: usize = SALT + 16;
const PAYLOAD: usize = NONCE + 12;
const MAX_BYTES: u64 = 4 * 1024 * 1024 * 1024;

fn cipher(password: &str, salt: &[u8]) -> Aes256Gcm {
    let mut key = [0; 32];
    pbkdf2::pbkdf2_hmac::<sha2::Sha256>(password.as_bytes(), salt, 250_000, &mut key);
    Aes256Gcm::new((&key).into())
}

pub(super) fn seal(zip: &mut Vec<u8>, password: &str) -> Result<[u8; PAYLOAD]> {
    let mut header = [0; PAYLOAD];
    header[..MAGIC.len()].copy_from_slice(MAGIC);
    header[MAGIC.len()] = 1;
    OsRng
        .try_fill_bytes(&mut header[SALT..])
        .map_err(|_| "Couldn’t protect the backup.")?;
    cipher(password, &header[SALT..NONCE])
        .encrypt_in_place(Nonce::from_slice(&header[NONCE..]), b"", zip)
        .map_err(|_| "Couldn’t protect the backup.")?;
    Ok(header)
}

pub(super) fn decrypt(data: &mut [u8], password: &str) -> Result<usize> {
    if !data.starts_with(MAGIC) || data.len() <= PAYLOAD + 16 {
        return Err(INVALID.into());
    }
    if data[MAGIC.len()] != 1 {
        return Err(NEWER.into());
    }
    let (header, sealed) = data.split_at_mut(PAYLOAD);
    let (zip, tag) = sealed.split_at_mut(sealed.len() - 16);
    cipher(password, &header[SALT..NONCE])
        .decrypt_in_place_detached(
            Nonce::from_slice(&header[NONCE..]),
            b"",
            zip,
            (&*tag).into(),
        )
        .map_err(|_| "That password is wrong.")?;
    Ok(PAYLOAD)
}

pub(super) fn open(path: &Path, password: Option<&str>) -> Result<Option<TempDir>> {
    let mut file = fs::File::open(path)?;
    let mut prefix = [0; 8];
    file.read_exact(&mut prefix).map_err(|_| INVALID)?;
    if &prefix == MAGIC {
        let Some(password) = password else {
            return Ok(None);
        };
        if file.metadata()?.len() > MAX_BYTES {
            return Err("This backup is too large to open.".into());
        }
        let mut bytes = prefix.to_vec();
        file.read_to_end(&mut bytes)?;
        let start = decrypt(&mut bytes, password)?;
        return unpack(Cursor::new(&bytes[start..bytes.len() - 16])).map(Some);
    }
    if !prefix.starts_with(b"PK") {
        return Err(INVALID.into());
    }
    file.rewind()?;
    unpack(file).map(Some)
}

// Windows also interprets backslashes, device names, trailing dots, and NTFS streams.
pub(super) fn safe_name(name: &str) -> bool {
    if name.is_empty()
        || name.ends_with(['.', ' '])
        || name.contains(['/', '\\', ':', '<', '>', '"', '|', '?', '*'])
        || name.chars().any(char::is_control)
    {
        return false;
    }
    let stem = name
        .split('.')
        .next()
        .unwrap_or_default()
        .trim_end()
        .to_ascii_uppercase();
    !matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) && !["COM", "LPT"].iter().any(|p| {
        stem.strip_prefix(p).is_some_and(|n| {
            n.chars().count() == 1
                && n.contains([
                    '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', '¹', '²', '³',
                ])
        })
    })
}

pub(super) fn unpack(reader: impl Read + Seek) -> Result<TempDir> {
    let mut zip = ZipArchive::new(reader).map_err(|_| INVALID)?;
    let folder = tempfile::Builder::new().prefix("tuff-import-").tempdir()?;
    let mut remaining = MAX_BYTES;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|_| INVALID)?;
        let name = entry.name().replace('\\', "/");
        let name = name.strip_suffix('/').unwrap_or(&name);
        if !matches!(
            entry.unix_mode().unwrap_or(0) & 0o170000,
            0 | 0o100000 | 0o040000
        ) || !name.split('/').all(safe_name)
        {
            return Err(INVALID.into());
        }
        if entry.is_dir() || name.starts_with("__MACOSX/") {
            continue;
        }
        let size = entry.size();
        remaining = remaining
            .checked_sub(size)
            .ok_or("This archive is too large to open.")?;
        let dest = folder.path().join(name);
        fs::create_dir_all(dest.parent().ok_or(INVALID)?)?;
        let mut file = fs::File::create_new(dest)?;
        if io::copy(&mut entry.by_ref().take(size + 1), &mut file)? != size {
            return Err(INVALID.into());
        }
    }
    Ok(folder)
}

pub(super) struct Pack {
    writer: ZipWriter<Cursor<Vec<u8>>>,
    remaining: u64,
}

impl Pack {
    pub(super) fn new() -> Self {
        Self {
            writer: ZipWriter::new(Cursor::new(Vec::new())),
            remaining: MAX_BYTES,
        }
    }

    // Don't create a backup larger than we can safely unpack on restore.
    fn start(&mut self, name: &str, size: u64) -> Result<()> {
        self.remaining = self
            .remaining
            .checked_sub(size)
            .ok_or("This backup is too large. Choose fewer items.")?;
        self.writer.start_file(
            name,
            SimpleFileOptions::default().compression_level(Some(1)),
        )?;
        Ok(())
    }

    pub(super) fn write(&mut self, name: &str, bytes: &[u8]) -> Result<()> {
        self.start(name, bytes.len() as u64)?;
        self.writer.write_all(bytes)?;
        Ok(())
    }

    pub(super) fn json(&mut self, name: &str, value: &impl Serialize) -> Result<()> {
        self.write(name, &serde_json::to_vec(value)?)
    }

    pub(super) fn copy(&mut self, name: &str, source: &Path) -> Result<()> {
        let meta = fs::symlink_metadata(source)?;
        if meta.is_symlink() || is_reparse_point(&meta) {
            return Err(format!("Can’t back up a link at {name}.").into());
        }
        if meta.is_dir() {
            for entry in fs::read_dir(source)? {
                let entry = entry?;
                let child = entry.file_name().into_string().map_err(|_| INVALID)?;
                if !safe_name(&child) {
                    return Err(INVALID.into());
                }
                self.copy(&format!("{name}/{child}"), &entry.path())?;
            }
        } else if meta.is_file() {
            let file = fs::File::open(source)?;
            let size = file.metadata()?.len();
            self.start(name, size)?;
            if io::copy(&mut file.take(size + 1), &mut self.writer)? != size {
                return Err(format!("{name} changed during backup. Try again.").into());
            }
        }
        Ok(())
    }

    pub(super) fn save(self, path: &Path, password: Option<&str>) -> Result<()> {
        let mut bytes = self.writer.finish()?.into_inner();
        if password.is_some() && bytes.len() as u64 + PAYLOAD as u64 + 16 > MAX_BYTES {
            return Err("This backup is too large. Choose fewer items.".into());
        }
        let header = password.map(|p| seal(&mut bytes, p)).transpose()?;
        let parent = path.parent().ok_or(INVALID)?;
        fs::create_dir_all(parent)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        if let Some(header) = header {
            file.write_all(&header)?;
        }
        file.write_all(&bytes)?;
        file.as_file().sync_all()?;
        file.persist(path)?;
        Ok(())
    }
}

pub(super) fn is_reparse_point(_meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        _meta.file_attributes() & 0x400 != 0
    }
    #[cfg(not(windows))]
    false
}
