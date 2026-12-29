<#
Builds Tuff for Windows: tuff-core (Swift) and the app (Rust), into windows\dist\<Debug|Release>-<x64|arm64>.
windows\README.md says what it needs installed.

  .\windows\build.ps1              build it (Release)
  .\windows\build.ps1 -Run         and start it
  .\windows\build.ps1 -Debug       a Debug build, which keeps its own data and takes TUFF_DEBUG_SCRIPT
  .\windows\build.ps1 -SkipCore    only the app, with the core built last time
  .\windows\build.ps1 -NoCore      only the app, which then has no history, bookmarks, passwords or sync
  .\windows\build.ps1 -Test        run the tests instead
  .\windows\build.ps1 -Zip         also make dist\TuffWindows-<arch>.zip
#>
param([switch]$Run, [switch]$Debug, [switch]$SkipCore, [switch]$NoCore, [switch]$Test, [switch]$Zip, [string]$Arch, [string]$Version)
$ErrorActionPreference = "Stop"

# The folder as it's spelled on disk. Windows doesn't mind "tuffbrowser", but Swift takes it for another folder and fails.
function OnDisk($path) {
    $folder = [IO.DirectoryInfo]$path
    if (-not $folder.Parent) { return $folder.FullName.ToUpper() }
    Join-Path (OnDisk $folder.Parent.FullName) $folder.Parent.GetFileSystemInfos($folder.Name)[0].Name
}
$windows = OnDisk $PSScriptRoot
$root = Split-Path $windows
if (-not $Arch) { $Arch = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq "Arm64") { "arm64" } else { "x64" } }
$target = switch ($Arch) {
    "arm64" { "aarch64-pc-windows-msvc" }
    "x64" { "x86_64-pc-windows-msvc" }
    default { throw "Use -Arch x64 or -Arch arm64." }
}
$config = if ($Debug) { "Debug" } else { "Release" }
$out = Join-Path $windows "dist\$config-$Arch"

function Need($command, $what) { if (-not (Get-Command $command -ErrorAction SilentlyContinue)) { throw "$what isn't installed (or this window was open before it was). See windows\README.md." } }
function Check($what) { if ($LASTEXITCODE -ne 0) { throw "$what failed." } }

# The core reaches the shared Swift code through links. Git writes them as small text files unless it may make links
# (Developer Mode and core.symlinks), so those become folder junctions, which need no permission, and Git is told not to mind.
foreach ($link in @(@("core\Sources\Tuff\Shared", "shared\TuffKit"), @("core\Sources\Tuff\TorrentEngine", "desktop\TuffBrowser\Downloads\Engine"),
    @("core\Sources\Tuff\Import", "desktop\TuffBrowser\Import"), @("core\Sources\Tuff\Viewers", "desktop\TuffBrowser\Web\Viewers"))) {
    $path = Join-Path $root $link[0]
    if (Test-Path $path -PathType Leaf) {
        Remove-Item $path -Force
        New-Item -ItemType Junction -Path $path -Target (Join-Path $root $link[1]) | Out-Null
        git -C $root update-index --skip-worktree $link[0].Replace("\", "/")
    }
}

# Swift's Clang is older than the C++ library of a new Visual Studio, whose headers object to that but work.
$swift = @("--package-path", (Join-Path $root "core"), "-Xcxx", "-D_ALLOW_COMPILER_AND_STL_VERSION_MISMATCH")
$env:TUFF_PUBLIC_SUFFIXES = Join-Path $root "shared\Resources\public_suffix_list.dat"

if ($Test) {
    Need swift "Swift"; Need cargo "Rust and Cargo"
    # The core's tests are links to the Mac's, and get the same treatment as the folders above. Made anew each time: Git puts
    # a new file in place of one it updates, which would leave a hard link on the old one.
    foreach ($entry in git -C $root ls-files -s core/Tests | Where-Object { $_ -match "^120000" }) {
        $name = ($entry -split "`t")[1]
        $path = Join-Path $root $name
        if ((Test-Path $path) -and (Get-Item $path).LinkType -eq "SymbolicLink") { continue }
        $target = Join-Path (Split-Path $path) (git -C $root cat-file blob ($entry -split " ")[1])
        Remove-Item $path -Force -ErrorAction SilentlyContinue
        New-Item -ItemType HardLink -Path $path -Target ([IO.Path]::GetFullPath($target)) | Out-Null
        git -C $root update-index --skip-worktree $name
    }
    swift test @swift; Check "The core's tests"
    swift build @swift --product tuff-core; Check "Building the core"
    $bin = swift build @swift --show-bin-path
    $env:TUFF_CORE = Join-Path $bin "tuff-core.exe"
    cargo test --locked --manifest-path (Join-Path $windows "Cargo.toml") --lib -- --include-ignored --skip stage_firefox_addon_from_store; Check "The app's tests"
    return
}

Need cargo "Rust and Cargo"
$core = Join-Path $windows "dist\core-$config-$Arch"
if (-not $NoCore -and (-not $SkipCore -or -not (Test-Path "$core\tuff-core.exe"))) {
    Need swift "Swift"
    Write-Host "Building tuff-core..."
    $kind = $config.ToLower()
    swift build @swift -c $kind --product tuff-core; Check "Building tuff-core"
    $bin = swift build @swift -c $kind --show-bin-path
    New-Item -ItemType Directory -Force $core | Out-Null
    Copy-Item "$bin\tuff-core.exe" $core
    Copy-Item $env:TUFF_PUBLIC_SUFFIXES $core
    # Swift's own libraries go along, so that Tuff runs on a PC without Swift.
    $runtime = Split-Path (Get-Command swiftCore.dll).Source
    Copy-Item "$runtime\*.dll" $core -Exclude "*XCTest*", "*Testing*"
    # And Microsoft's C++ library, which the PC may not have either.
    foreach ($name in "vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll") {
        if (-not (Test-Path "$core\$name") -and (Test-Path "$env:SystemRoot\System32\$name")) { Copy-Item "$env:SystemRoot\System32\$name" $core }
    }
}

& (Join-Path $windows "scripts\pdfjs.ps1")
& (Join-Path $windows "scripts\bergamot.ps1")

Write-Host "Building the app..."
Get-Process Tuff, tuff-core -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$out\*" } | Stop-Process -Force
$cargoArgs = @("build", "--locked", "--manifest-path", (Join-Path $windows "Cargo.toml"),
    "--bin", "Tuff", "--target", $target, "--target-dir", (Join-Path $windows "target"))
if (-not $Debug) { $cargoArgs += "--release" }
$previousVersion = $env:TUFF_VERSION
try {
    if ($Version) { $env:TUFF_VERSION = $Version } else { Remove-Item Env:TUFF_VERSION -ErrorAction SilentlyContinue }
    cargo @cargoArgs
    Check "Building the app"
} finally { $env:TUFF_VERSION = $previousVersion }

# Stage a complete distribution. A previous .NET build or a -NoCore run
# must never leave libraries or a mismatched Swift executable in this one.
$staging = "$out.staging-$PID"
New-Item -ItemType Directory -Force $staging | Out-Null
try {
    $kind = $config.ToLowerInvariant()
    Copy-Item "$windows\target\$target\$kind\Tuff.exe" $staging
    Copy-Item "$windows\Tuff.App\Tuff.ico" $staging
    Copy-Item "$windows\Tuff.App\Pages" $staging -Recurse
    if (-not $NoCore) { Copy-Item $core "$staging\core" -Recurse }
    if (Test-Path $out) { Remove-Item $out -Recurse -Force }
    Move-Item $staging $out
} finally {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }
}
if ($Zip) { Compress-Archive "$out\*" (Join-Path $windows "dist\TuffWindows-$Arch.zip") -Force }
Write-Host "Built $out\Tuff.exe"
if ($Run) { Start-Process "$out\Tuff.exe" }
