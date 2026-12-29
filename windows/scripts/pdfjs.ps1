<#
Puts what the PDF viewer's page (Tuff.App/Pages/viewers/pdf.html) is made with in Pages/viewers/pdfjs: Mozilla's pdf.js, which shows
PDFs, and pdf-lib, which writes in them. Not kept in Git: build.ps1 runs this, and it does nothing once they're there. Each package is
only used when it is exactly the one named here.
#>
$ErrorActionPreference = "Stop"
$to = Join-Path $PSScriptRoot "..\Tuff.App\Pages\viewers\pdfjs"
$packages = @(
    @{ Url = "https://registry.npmjs.org/pdfjs-dist/-/pdfjs-dist-6.5.438.tgz"; Sha512 = "vg8Pw1x+AFKy4AMDvhuWl5cOYV8d698UoEANoFFhc79hqXDnZQqnOXoxw3HG907WHOg1JYOvLhP756boddFxpA=="; Licence = "LICENSE"; As = "LICENSE-pdfjs.txt"
       Files = "build/pdf.min.mjs", "build/pdf.worker.min.mjs", "web/pdf_viewer.mjs", "web/pdf_viewer.css", "cmaps/*.bcmap", "standard_fonts/*.*", "wasm/jbig2.wasm", "wasm/openjpeg.wasm", "wasm/qcms_bg.wasm", "wasm/LICENSE_*" },
    @{ Url = "https://registry.npmjs.org/@cantoo/pdf-lib/-/pdf-lib-2.11.1.tgz"; Sha512 = "lYuRJFfXgoP8WVE8HYSeoLfDcnSXmjMLmdZS7YvmYHngbcZfiqDOruHrZBqjYizkrNa4ad1yW4WCrPYyb26T3Q=="; Licence = "LICENSE.md"; As = "LICENSE-pdf-lib.md"
       Files = @("dist/pdf-lib.min.js") }
)
$names = ($packages | ForEach-Object { $_.Url }) -join "`n"
$made = Join-Path $to "made-from.txt"
if ((Test-Path $made) -and (Get-Content $made -Raw).Trim().Replace("`r", "") -eq $names) { return }

$ProgressPreference = "SilentlyContinue"
# One download that fails says little: servers have bad moments.
function Get-File($url, $to) {
    for ($try = 1; ; $try++) {
        try { Invoke-WebRequest $url -OutFile $to -UseBasicParsing; return }
        catch { if ($try -ge 4) { throw }; Write-Host "That failed ($($_.Exception.Message)). Trying again..."; Start-Sleep -Seconds (5 * $try) }
    }
}
$work = Join-Path ([IO.Path]::GetTempPath()) "tuff-pdfjs-$PID"
try {
    Remove-Item $to -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force $to | Out-Null
    foreach ($package in $packages) {
        $folder = Join-Path $work ([guid]::NewGuid())
        New-Item -ItemType Directory -Force $folder | Out-Null
        Write-Host "Getting $($package.Url)..."
        Get-File $package.Url "$folder\package.tgz"
        $sha = [Security.Cryptography.SHA512]::Create()
        $bytes = [IO.File]::ReadAllBytes("$folder\package.tgz")
        if ([Convert]::ToBase64String($sha.ComputeHash($bytes)) -ne $package.Sha512) { throw "$($package.Url) isn't the file it was." }
        # Windows' own tar: Git's takes "C:" for another computer.
        & "$env:SystemRoot\System32\tar.exe" -xzf "$folder\package.tgz" -C $folder
        if ($LASTEXITCODE -ne 0) { throw "Unpacking $($package.Url) failed." }
        foreach ($file in $package.Files) { Copy-Item (Join-Path "$folder\package" $file) $to }
        Copy-Item (Join-Path "$folder\package" $package.Licence) (Join-Path $to $package.As)
    }
    [IO.File]::WriteAllText($made, $names)
}
finally { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
