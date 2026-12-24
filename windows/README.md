# Tuff for Windows

Windows 11, x64 and ARM64. The plan and what's done are in [PLAN.md](PLAN.md).

## Setting up a PC

In a terminal (PowerShell):

```powershell
winget install --id Git.Git
winget install --id Microsoft.DotNet.SDK.10
winget install --id Microsoft.VisualStudio.2022.BuildTools --override "--quiet --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
winget install --id Swift.Toolchain --version 6.4.4
```

Close the terminal and open a new one, so that it finds them. Then:

```powershell
git clone https://github.com/beckettclarke/TuffBrowser
cd TuffBrowser
powershell -ExecutionPolicy Bypass -File windows\build.ps1 -Run
```

The first build takes several minutes; later ones are quick. The app ends up in `windows\dist\Release-x64` (or `-arm64`) and runs
from there; nothing is installed. Its data is in `%LOCALAPPDATA%\Tuff`.

- `build.ps1 -SkipCore -Run` builds only the C# part.
- `build.ps1 -Debug -Run` makes a Debug build. It keeps its data apart, in `%LOCALAPPDATA%\Tuff (Debug)`.
- The first build fetches pdf.js and pdf-lib for the PDF viewer (`scripts/pdfjs.ps1`) and Mozilla's translator (`scripts/bergamot.ps1`), so it needs the internet.
- `build.ps1 -Test` runs the tests.

When something goes wrong, look in `%LOCALAPPDATA%\Tuff\Cache\tuff.log` (Settings → Advanced has a button for it).

## The installer and updates

`windows\scripts\installer.ps1` packs a Release build with [Velopack](https://velopack.io) into `windows\dist\installer-x64`: a setup program, and the
files the updater reads. It publishes nothing; what a release needs is in the script's header. Tuff installs into `%LOCALAPPDATA%\TuffBrowser`, for one user,
without asking for an administrator. The user's data stays apart in `%LOCALAPPDATA%\Tuff`, also after uninstalling. Tuff looks for updates in this
repo's GitHub Releases once a day (Settings → About); a build that wasn't installed doesn't.

## How it's laid out

| | |
| --- | --- |
| `Tuff.App` | The app: WinUI 3 and WebView2, all in C# with no XAML files, so it type-checks on a Mac too |
| `Tuff.Model` | Tabs, spaces, session, settings, shortcuts. No Windows in it; `Tuff.Tests` runs anywhere |
| `../core` | `tuff-core.exe`: the Mac app's Swift code for history, bookmarks, passwords, search, sync and torrents. The app starts it and talks JSON over its pipes |
| `scripts` | `installer.ps1` packs the installer; `pages.py` and `icons.py` make files the app includes; `try.ps1` runs a Debug build with a debug script |

On a Mac: `dotnet build -p:TypeCheck=true windows/Tuff.App` finds compile errors without Windows, `dotnet test windows/Tuff.Tests`
runs the model's tests, and `cd core && TUFF_PUBLIC_SUFFIXES="$PWD/../shared/Resources/public_suffix_list.dat" swift test` the core's.

## Telling it what to do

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
| `--command <name>` | Any command, by its name in `Tuff.Model/Commands.cs` |

## Trying things without hands

A Debug build runs the commands in `TUFF_DEBUG_SCRIPT` (listed in `Tuff.App/Support/DebugScript.cs`), on the data in `TUFF_DATA_DIR`:

```powershell
.\windows\scripts\try.ps1 "open https://example.com; load; snap out\page.png"
```

With `TUFF_TORRENTS_LOCAL=1` torrents only listen on this PC and leave the router alone, so Windows Firewall has nothing to ask.

CI does this on x64 and ARM64 for every push, and keeps the pictures.
