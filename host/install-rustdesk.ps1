# Install the pinned RustDesk client from the official GitHub release,
# verify SHA256 before running anything, install silently, launch it.
# Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')

$stepFile = Join-Path $ResultsDir 'step-rustdesk-install.json'
$url = 'https://github.com/rustdesk/rustdesk/releases/download/1.5.4/rustdesk-1.5.4-x86_64.exe'
$sha = '9661a978cf138453dfffd6db3140fd5a8775a66c98bc676d247db576388673e0'
$exe = Join-Path $env:TEMP 'rustdesk-1.5.4-x86_64.exe'
try {
    & curl.exe -sSL --retry 3 -o $exe $url
    if (-not (Test-Hash -Path $exe -ExpectedSha256 $sha)) {
        Write-StepResult -Path $stepFile -Step 'rustdesk install' -Status 'FAIL' `
            -Evidence 'downloaded installer failed SHA256 verification; not executed' `
            -Data @{ url = $url }
        return
    }
    # The RustDesk installer binary doubles as the application: after a
    # silent install it may keep running as the app instead of exiting.
    # Wait bounded, then judge by the installed exe's presence, not by the
    # installer process's lifetime.
    $p = Start-Process -FilePath $exe -ArgumentList '--silent-install' -PassThru
    $exited = $p.WaitForExit(180000)
    if (-not $exited) { Write-Host 'installer process still running after 180s (expected if it became the app); continuing' }
    $installExit = if ($exited) { $p.ExitCode } else { -1 }
    Start-Sleep -Seconds 5
    $installed = 'C:\Program Files\RustDesk\RustDesk.exe'
    $found = Test-Path $installed
    if (-not $found) {
        $alt = Get-ChildItem 'C:\Program Files' -Recurse -Filter 'rustdesk.exe' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($alt) { $installed = $alt.FullName; $found = $true }
    }
    $proc = $null; $title = $null
    if ($found) {
        $proc = Start-Process -FilePath $installed -PassThru
        Start-Sleep -Seconds 12
        $proc.Refresh()
        $title = $proc.MainWindowTitle
    }
    $svc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
    Write-StepResult -Path $stepFile -Step 'rustdesk install' -Status $(if ($found) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("sha256 verified; installer exited={0} exit={1}; exe present={2}; launched pid={3} window='{4}'; service={5}" -f `
            $exited, $installExit, $found, $(if ($proc) { $proc.Id } else { -1 }), $title, `
            $(if ($svc) { $svc.Status } else { 'absent' })) `
        -Data @{ url = $url; sha256 = $sha; exePath = $installed; session = Get-SessionFacts }
} catch {
    Write-StepResult -Path $stepFile -Step 'rustdesk install' -Status 'FAIL' `
        -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ url = $url; session = Get-SessionFacts }
}

exit 0
