#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    tuff_windows::app::run()
}

#[cfg(not(windows))]
fn main() {
    eprintln!("Tuff for Windows needs Windows 11 and WebView2.");
}
