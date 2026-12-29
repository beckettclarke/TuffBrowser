//! One Viewer per tab. Ordinary pages never get a host message handler. File
//! tabs get a fresh WebView2, an origin of their own and no external navigation.
#[cfg(any(windows, test))]
#[cfg_attr(not(windows), allow(dead_code))]
mod bergamot;
#[cfg(windows)]
mod bergamot_web;
#[cfg_attr(not(windows), allow(dead_code))]
mod files;
#[cfg(windows)]
mod host;
#[cfg(windows)]
mod native;
#[cfg(any(windows, test))]
mod requests;
#[cfg(windows)]
pub(crate) mod tools;
#[cfg(windows)]
mod translate;
#[cfg(windows)]
pub use host::Viewer;

pub fn handles(url: &str) -> bool {
    files::LocalFile::parse(url).is_ok()
}

/// MediaSession action hooks for normal tabs, installed before page scripts.
pub fn media_script() -> Result<String, String> {
    std::fs::read_to_string(files::pages()?.join("media.js"))
        .map(|js| js.replace("{{key}}", "__tuffMedia"))
        .map_err(files::error)
}

#[cfg(test)]
mod tests;
