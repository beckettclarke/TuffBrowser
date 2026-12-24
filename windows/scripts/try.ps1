<#
Runs a Debug build with a debug script (Support/DebugScript.cs) on data of its own, and waits for it to say it's done.
  .\windows\scripts\try.ps1 "open https://example.com; load; snap out\page.png"  (or a file of commands)
Prints the script's log, then the app's.
#>
param([Parameter(Mandatory)][string]$Script, [int]$Seconds = 240, [string]$Data = (Join-Path $env:TEMP "tuff-try"), [switch]$Keep)
if (Test-Path $Script) { $Script = Get-Content $Script -Raw -Encoding UTF8 }
$arch = if ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq "Arm64") { "arm64" } else { "x64" }
if (-not $Keep) { Remove-Item $Data -Recurse -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $Data | Out-Null
$log = Join-Path $Data "script.log"
Set-Content $log ""  # The last run's says it's done.
$env:TUFF_DATA_DIR = $Data; $env:TUFF_DEBUG_SCRIPT = $Script; $env:TUFF_DEBUG_LOG = $log
$dist = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\dist\Debug-$arch"))
$app = Start-Process "$dist\Tuff.exe" -PassThru
$end = (Get-Date).AddSeconds($Seconds)
do { Start-Sleep 1 } until ($app.HasExited -or (Get-Date) -gt $end -or ((Test-Path $log) -and (Select-String -Path $log -Pattern "^done$" -Quiet)))
if ($app.HasExited) { "Tuff exited with $($app.ExitCode)" }
elseif ((Get-Date) -gt $end) { "Out of time" }
if (-not $app.HasExited) { Stop-Process $app -Force }
# Only this build's: someone may be using another Tuff.
Get-Process tuff-core -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$dist\*" } | Stop-Process -Force -ErrorAction SilentlyContinue
"--- script"; if (Test-Path $log) { Get-Content $log -Encoding UTF8 }
"--- app"; if (Test-Path "$Data\Cache\tuff.log") { Get-Content "$Data\Cache\tuff.log" -Encoding UTF8 }
if (-not (Test-Path $log)) {
    "--- Windows' log"
    Get-WinEvent -FilterHashtable @{ LogName = "Application"; StartTime = (Get-Date).AddMinutes(-5) } -ErrorAction SilentlyContinue |
        Where-Object { $_.ProviderName -match "\.NET Runtime|Application Error" } | Select-Object -First 4 | ForEach-Object { $_.Message }
}
Remove-Item env:TUFF_DEBUG_SCRIPT
