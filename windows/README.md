# Tuff for Windows

Tuff runs on Windows 11 for x64 and ARM64. The Windows app is a Rust executable using Win32 and Microsoft Edge WebView2. It launches the shared Swift core as a child process and exchanges newline-delimited JSON over pipes.

## Build and run

Install the following tools in PowerShell. The Visual Studio C++ tools supply the MSVC linker and Windows SDK used by Rust and Swift. The Evergreen WebView2 Runtime normally comes with Windows 11.

```powershell
winget install --id Git.Git
winget install --id Microsoft.VisualStudio.2022.BuildTools --override "--quiet --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
winget install --id Rustlang.Rustup
winget install --id Swift.Toolchain --version 6.4.4
```

Open a new terminal, then run these commands from a checkout of TuffBrowser.

```powershell
rustup default stable
powershell -ExecutionPolicy Bypass -File windows\build.ps1 -Debug -Run
```

The build uses the native architecture. The first run downloads Cargo dependencies, PDF.js, pdf-lib and Mozilla's Bergamot translation engine. Translation packs download as needed. The build stages the executable, pages and Swift runtime together under `windows\dist\Debug-x64` or `Debug-arm64`.

| Build option | Result |
| --- | --- |
| No options | Build the Release distribution for this PC |
| `-Debug` | Use debug checks, scripting and a separate data directory |
| `-Run` | Start the staged executable |
| `-SkipCore` | Reuse a previously built core for this configuration when available |
| `-NoCore` | Build the host alone for UI work. Services such as bookmarks, history, passwords and sync need the core |
| `-Test` | Run the Swift tests and Rust tests, including the pipe integration tests |
| `-Zip` | Make a portable ZIP of the staged distribution |

Release uses `%LOCALAPPDATA%\Tuff` and Debug uses `%LOCALAPPDATA%\Tuff (Debug)`. Both keep the existing `Data` and `Cache` layout. For an isolated run, set `TUFF_DATA_DIR` to an empty folder. Look in `Cache\tuff.log` for startup errors.

## Implementation

| Path | Responsibilities |
| --- | --- |
| `src/app.rs`, `src/app/` | Win32 windows, COM event loop, WebView2 controllers, commands and service routing |
| `src/browser/`, `src/storage.rs` | Tabs, spaces, profiles, session files, recovery and single-instance forwarding |
| `src/chrome.rs`, `src/settings.rs`, `src/pages/` | Rust-rendered local documents with embedded HTML, CSS and JavaScript for interaction |
| `src/core.rs`, `../core/` | Pipe client and the shared Swift executable. The torrent engine starts separately on demand |
| `src/sites/`, `src/extensions/`, `src/vault/` | Site policy, extension packages, blocking, saved details and Windows Hello |
| `src/backup/`, `src/downloads/`, `src/viewer/`, `src/shell/` | Import, backup, transfers, file viewers, translation, shell integration and updates |
| `Tuff.App/` | Windows icon, application manifest and page assets |
| `scripts/` | Packaging, test drives and generation of shared page assets and Fluent icons |

Browser controls and settings use dedicated WebView2 controllers. Regular site controllers have host messaging and host objects disabled. File viewers use a separate controller and an origin specific to the document. A settings request goes through a list of supported operations for the active profile.

Installed builds can send anonymous launch, update and daily usage counts to PostHog. New profiles start with sharing off. The choice in **Settings → Privacy** stays local when importing or restoring settings. Debug builds, portable copies and test profiles never report usage.

### Current differences

- Use **Fill Saved Details** from the page menu for a focused field in an HTTPS page. The app asks for Windows Hello verification. Automatic password-save offers, suggestions as you type and filling inside payment iframes are unavailable.
- Extensions use WebView2's Chromium APIs. Compatible Firefox and Manifest V2 packages are converted for review. Persistent background pages and the former custom extension API layer are unsupported. Popups open as tabs and extension panels use split view.
- The former Whisper speech service and restoration of session-only cookies across restarts are absent. Profiles still use WebView2's persistent cookie store.
- [PLAN.md](PLAN.md) and [MAC-DIFFERENCES.md](MAC-DIFFERENCES.md) describe the earlier implementation.

## Testing

The platform-independent Rust tests also run on macOS. For the integration tests, build the shared executable and point the client at it. The optional live Firefox store check can be run separately.

```sh
swift build --package-path core --product tuff-core
export TUFF_CORE="$(swift build --package-path core --show-bin-path)/tuff-core"
export TUFF_PUBLIC_SUFFIXES="$PWD/shared/Resources/public_suffix_list.dat"
cargo test --locked --manifest-path windows/Cargo.toml --lib -- --include-ignored --skip stage_firefox_addon_from_store
cargo fmt --manifest-path windows/Cargo.toml --check
cargo clippy --locked --manifest-path windows/Cargo.toml --all-targets -- -D warnings
python3 windows/scripts/pages.py --check
python3 windows/scripts/shield.py --check
```

The Windows workflows run a host-only build on x64 and build the app with Swift on x64 and ARM64. The debug tour runs with its own profile and saves screenshots as CI artifacts.

## Installer and updates

`windows\scripts\installer.ps1` uses the Velopack CLI pinned in `.config\dotnet-tools.json`. Install the .NET 10 SDK on the packaging machine for that tool. The app itself runs without .NET. The installer goes under `windows\dist\installer-<arch>` and installs per user in `%LOCALAPPDATA%\TuffBrowser`. Building and packaging leave publication to a separate release step.

## Command line

`Tuff.exe` takes commands, also while Tuff runs: the taskbar's list uses them, and scripts can, as AppleScript does on the Mac.

| Command | Does |
|---|---|
| `<address or file>` | Opens it in a new tab |
| `--new-tab [address or search]`, `--new-window [address]`, `--incognito [address]` | Opens one |
| `--go <address or search>` | Goes there in the tab you're on |
| `--space <name>` | Switches to a space |
| `--tabs <file>` | Writes every tab to a file as JSON, with the `id` the next ones take |
| `--app <id> [address]` | Opens an installed web app, as its shortcut in the Start menu does |
| `--select <id>`, `--close <id>`, `--reload [id]`, `--back [id]`, `--forward [id]` | Does that to a tab, or to the one you're on |
| `--command <name>` | Any command, by its name in `src/settings/commands.json` |

## Debug scripts

A Debug build runs the commands in `TUFF_DEBUG_SCRIPT` (listed in `src/debug.rs`), on the data in `TUFF_DATA_DIR`:

```powershell
.\windows\scripts\try.ps1 "open https://example.com; load; snap out\page.png"
```

With `TUFF_TORRENTS_LOCAL=1` torrents only listen on this PC and leave the router alone, so Windows Firewall has nothing to ask.
