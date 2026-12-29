<#
Packs a Release build into an installer and the files the updater reads, in windows\dist\installer-<arch>. Publishes nothing.

  .\windows\scripts\installer.ps1                                     build and pack, with the version in Cargo.toml
  .\windows\scripts\installer.ps1 -Version 1.3.0 -Notes notes.md      what a release needs
  .\windows\scripts\installer.ps1 -SkipBuild                          pack dist\Release-<arch> as it is
  .\windows\scripts\installer.ps1 -AzureSign metadata.json            sign it with Azure Artifact Signing (needs the account)

Everything it makes goes on the GitHub release with the tag v<version>, as it is: TuffBrowser-win-<arch>-Setup.exe is the
installer, and the rest is for the updater. Nightly versions (1.3.0-nightly.20261224) go on a prerelease. Older packages in the
folder are used to make small updates out of. None of the names may begin with "Tuff-": the Mac's updater looks for those.

To try the updater without a release, install one version, pack a newer one, and start Tuff with TUFF_UPDATE_FEED set to the folder.
#>
param([string]$Version, [string]$Notes, [string]$Arch, [string]$Out, [string]$AzureSign, [switch]$SkipBuild)
$ErrorActionPreference = "Stop"
$windows = Split-Path $PSScriptRoot
if (-not $Arch) { $Arch = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq "Arm64") { "arm64" } else { "x64" } }
if (-not $Version) {
    $metadata = cargo metadata --locked --no-deps --format-version 1 --manifest-path (Join-Path $windows "Cargo.toml") | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "Could not read the Windows version." }
    $Version = $metadata.packages[0].version
}
if (-not $Out) { $Out = Join-Path $windows "dist\installer-$Arch" }
if (-not $SkipBuild) { & (Join-Path $windows "build.ps1") -Arch $Arch -Version $Version }
$app = Join-Path $windows "dist\Release-$Arch"
if (-not (Test-Path "$app\core\tuff-core.exe")) { throw "$app has no core: build it without -NoCore." }

$with = @("--packId", "TuffBrowser", "--packTitle", "Tuff", "--packAuthors", "Tuff", "--packVersion", $Version, "--packDir", $app, "--mainExe", "Tuff.exe",
    "--runtime", "win-$Arch", "--channel", "win-$Arch", "--icon", (Join-Path $windows "Tuff.App\Tuff.ico"), "--framework", "webview2", "--outputDir", $Out)
if ($Notes) { $with += "--releaseNotes", (Resolve-Path $Notes).Path }
if ($AzureSign) { $with += "--azureTrustedSignFile", (Resolve-Path $AzureSign).Path } else { Write-Warning "Not signed: Windows will warn people who open the installer." }
Push-Location $windows  # Where the tool's version is written down (.config\dotnet-tools.json).
try {
    dotnet tool restore; if ($LASTEXITCODE) { throw "The packing tool couldn't be installed." }
    dotnet vpk pack @with; if ($LASTEXITCODE) { throw "Packing failed." }
} finally { Pop-Location }
Get-ChildItem $Out -File | Sort-Object Name | ForEach-Object { "{0,9:N1} MB  {1}" -f ($_.Length / 1MB), $_.Name }
