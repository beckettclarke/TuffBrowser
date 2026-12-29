<#
Puts Mozilla's translation engine (Bergamot, MPL 2.0: what Firefox translates pages with) in Tuff.App/Pages/translate/bergamot, for
Services/Translator.cs. Not kept in Git: build.ps1 runs this, and it does nothing once it's there. Each file is only used when it is
exactly the one named here. The languages themselves come from Mozilla when a user first needs one.
#>
$ErrorActionPreference = "Stop"
$to = Join-Path $PSScriptRoot "..\Tuff.App\Pages\translate\bergamot"
$files = @(
    @{ Url = "https://raw.githubusercontent.com/mozilla-firefox/firefox/48d55cf7ec80093903e2ef7f58b61a84a22ef716/toolkit/components/translations/bergamot-translator/bergamot-translator.js"; As = "bergamot-translator.js"
       Sha256 = "faff1ef6285b0d26f01787776fd49299dfb756ecb9688aa990c250e66797b47d" },
    @{ Url = "https://firefox-settings-attachments.cdn.mozilla.net/main-workspace/translations-wasm/05082c31-aee8-4249-9e01-c1865afd7520.wasm"; As = "bergamot-translator.wasm"
       Sha256 = "a3a89d9ad0a4ed8f27bf3e403701b23f5709816f6376438503f2fa5b0182c2dc" }
)
$ProgressPreference = "SilentlyContinue"
# One download that fails says little: servers have bad moments.
function Get-File($url, $to) {
    for ($try = 1; ; $try++) {
        try { Invoke-WebRequest $url -OutFile $to -UseBasicParsing; return }
        catch { if ($try -ge 4) { throw }; Write-Host "That failed ($($_.Exception.Message)). Trying again..."; Start-Sleep -Seconds (5 * $try) }
    }
}
New-Item -ItemType Directory -Force $to | Out-Null
foreach ($file in $files) {
    $target = Join-Path $to $file.As
    if ((Test-Path $target) -and (Get-FileHash $target -Algorithm SHA256).Hash -eq $file.Sha256) { continue }
    Write-Host "Getting $($file.Url)..."
    Get-File $file.Url "$target.part"
    if ((Get-FileHash "$target.part" -Algorithm SHA256).Hash -ne $file.Sha256) { Remove-Item "$target.part"; throw "$($file.Url) isn't the file it was." }
    Move-Item "$target.part" $target -Force
}
