# RustDesk install via winget (slice 2 substitution, authored fresh).
# Pins RustDesk.RustDesk 1.5.4 exactly. Provenance is taken from the winget
# manifest itself (winget show output: installer URL + SHA256), following
# the manifest-provenance pattern used for the Horizon Client in slice 1.
# If the exact version is not offered by winget, this script does NOT
# substitute another version or route: it records FAIL, sets the
# 'installed' step output to false, and the workflow's owner-authorized
# fallback step decides what happens next.
# Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')

$stepFile = Join-Path $ResultsDir 'step-rustdesk-install.json'
$wingetStepFile = Join-Path $ResultsDir 'step-rustdesk-install-winget.json'
$manifestFile = Join-Path $ResultsDir 'winget-rustdesk-manifest.txt'
$packageId = 'RustDesk.RustDesk'
$version = '1.5.4'
New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null

function Set-InstalledOutput([bool]$value) {
    if ($env:GITHUB_OUTPUT) {
        Add-Content -Path $env:GITHUB_OUTPUT -Value ("installed={0}" -f $value.ToString().ToLowerInvariant()) -Encoding UTF8
        Add-Content -Path $env:GITHUB_OUTPUT -Value ("route={0}" -f $(if ($value) { 'winget' } else { 'none' })) -Encoding UTF8
    }
}
function Write-WingetResult([string]$Status, [string]$Evidence, [hashtable]$Data) {
    Write-StepResult -Path $wingetStepFile -Step 'rustdesk install (winget)' -Status $Status -Evidence $Evidence -Data $Data
    if ($Status -ne 'PASS') {
        # Preserve the winget route's own record even if a later fallback
        # step overwrites the canonical step-rustdesk-install.json.
        Write-StepResult -Path $stepFile -Step 'rustdesk install' -Status $Status -Evidence $Evidence -Data $Data
    }
}

try {
    $winget = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if (-not $winget) {
        Write-WingetResult 'FAIL' 'winget.exe not found on this runner' @{ packageId = $packageId; requestedVersion = $version; session = Get-SessionFacts }
        Set-InstalledOutput $false
        exit 0
    }

    # What versions does winget actually offer for this package?
    $versionsOut = & winget.exe show --id $packageId --exact --versions --source winget --accept-source-agreements 2>&1 | Out-String
    $versionsExit = $LASTEXITCODE
    $offered = @()
    foreach ($line in ($versionsOut -split "`n")) {
        $t = $line.Trim()
        if ($t -match '^\d+\.\d+\.\d+') { $offered += $t }
    }
    $exactOffered = $offered -contains $version

    # Manifest evidence for the exact requested version (URL + hash).
    $showOut = & winget.exe show --id $packageId --exact --version $version --source winget --accept-source-agreements 2>&1 | Out-String
    $showExit = $LASTEXITCODE
    Set-Content -Path $manifestFile -Value $showOut -Encoding UTF8
    $installerUrl = $null; $installerSha = $null
    foreach ($line in ($showOut -split "`n")) {
        if ($line -match 'Installer Url:\s*(\S+)') { $installerUrl = $Matches[1] }
        if ($line -match 'Installer SHA256:\s*([0-9A-Fa-f]{64})') { $installerSha = $Matches[1].ToUpperInvariant() }
    }

    if (-not $exactOffered -or $showExit -ne 0) {
        Write-WingetResult 'FAIL' ("winget cannot pin {0} {1} exactly: versions query exit={2}, show exit={3}, exact offered={4}; offered versions: {5}" -f `
            $packageId, $version, $versionsExit, $showExit, $exactOffered, ($offered -join ', ')) `
            @{ packageId = $packageId; requestedVersion = $version; offeredVersions = $offered; exactOffered = $exactOffered
               showExit = $showExit; versionsExit = $versionsExit; session = Get-SessionFacts }
        Set-InstalledOutput $false
        exit 0
    }

    $installOut = & winget.exe install --id $packageId --exact --version $version --source winget `
        --scope machine --silent --disable-interactivity `
        --accept-package-agreements --accept-source-agreements 2>&1 | Out-String
    $installExit = $LASTEXITCODE
    Set-Content -Path (Join-Path $ResultsDir 'winget-rustdesk-install.txt') -Value $installOut -Encoding UTF8

    $installed = 'C:\Program Files\RustDesk\RustDesk.exe'
    $found = Test-Path $installed
    if (-not $found) {
        $alt = Get-ChildItem 'C:\Program Files' -Recurse -Filter 'rustdesk.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($alt) { $installed = $alt.FullName; $found = $true }
    }
    $proc = $null; $title = $null
    if ($found) {
        $proc = Start-Process -FilePath $installed -PassThru
        Start-Sleep -Seconds 12
        try { $proc.Refresh(); $title = $proc.MainWindowTitle } catch {}
    }
    $svc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    $ok = ($installExit -eq 0) -and $found
    Write-StepResult -Path $stepFile -Step 'rustdesk install' -Status $(if ($ok) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("winget install {0} {1}: exit={2}; manifest installer={3} sha256={4}; exe present={5}; launched pid={6} window='{7}'; service={8}" -f `
            $packageId, $version, $installExit, $installerUrl, $installerSha, $found, `
            $(if ($proc) { $proc.Id } else { -1 }), $title, $(if ($svc) { $svc.Status } else { 'absent' })) `
        -Data @{ route = 'winget'; packageId = $packageId; version = $version; installerUrl = $installerUrl; installerSha256 = $installerSha
                 exePath = $installed; session = Get-SessionFacts }
    Write-StepResult -Path $wingetStepFile -Step 'rustdesk install (winget)' -Status $(if ($ok) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("winget route: install exit={0}; exe present={1}" -f $installExit, $found) `
        -Data @{ route = 'winget'; packageId = $packageId; version = $version; installerUrl = $installerUrl; installerSha256 = $installerSha; session = Get-SessionFacts }
    Set-InstalledOutput $ok
} catch {
    Write-WingetResult 'FAIL' ("exception: {0}" -f $_.Exception.Message) @{ packageId = $packageId; requestedVersion = $version; session = Get-SessionFacts }
    Set-InstalledOutput $false
}
exit 0
