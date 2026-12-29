#[cfg(windows)]
pub mod app;
pub mod backup;
pub mod browser;
pub mod chrome;
pub mod core;
#[cfg(debug_assertions)]
pub mod debug;
pub mod downloads;
pub mod extensions;
pub mod launch;
pub mod links;
pub mod pages;
pub mod settings;
pub mod shell;
pub mod sites;
pub mod storage;
#[cfg(any(windows, test))]
pub mod vault;
pub mod viewer;
