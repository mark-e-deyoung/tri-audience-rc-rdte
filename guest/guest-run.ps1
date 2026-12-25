# In-guest harness driver. Runs at first logon inside the guest's
# interactive desktop session (launched by the answer file's
# FirstLogonCommands from the payload volume). Runs the same census and
# keyboard harness as the host job, against the guest desktop, then writes
# a done flag and shuts the guest down. Windows PowerShell 5.1 compatible.
$ErrorActionPreference = 'Continue'

$payloadDir = $PSScriptRoot                      # <drive>:\payload
$payloadRoot = Split-Path -Parent $payloadDir    # <drive>:\
$resultsDir = Join-Path $payloadRoot 'results'
New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null
$work = 'C:\rdte'
New-Item -ItemType Directory -Force -Path $work | Out-Null

. (Join-Path $payloadDir 'harness\lib.ps1')
$harness = Join-Path $payloadDir 'harness'

Write-StepResult -Path (Join-Path $resultsDir 'step-guest-session.json') -Step 'guest interactive session' `
    -Status 'PASS' -Evidence 'guest-run.ps1 executing at first logon' -Data @{ session = Get-SessionFacts }

function Invoke-GuestCensus {
    param([string]$Label, [string[]]$ProcessNames, [string]$AbsentReason)
    $outFile = Join-Path $resultsDir ("census-{0}.json" -f $Label)
    $present = @()
    foreach ($n in $ProcessNames) { $present += @(Get-Process -Name $n -ErrorAction SilentlyContinue) }
    if ($present.Count -eq 0) {
        Write-StepResult -Path (Join-Path $resultsDir ("step-census-{0}.json" -f $Label)) `
            -Step ("uia census (guest): {0}" -f $Label) -Status 'NOT_RUN' -Evidence $AbsentReason `
            -Data @{ session = Get-SessionFacts }
        return
    }
    & (Join-Path $harness 'uia-census.ps1') -ProcessNames $ProcessNames -OutFile $outFile | Out-Null
    $c = $null
    try { $c = Get-Content $outFile -Raw | ConvertFrom-Json } catch {}
    $wins = 0; $elems = 0; $named = 0; $depth = 0
    if ($c) {
        $wins = @($c.windows).Count
        foreach ($w in @($c.windows)) { $elems += $w.elementCount; $named += $w.namedElements; if ($w.maxDepth -gt $depth) { $depth = $w.maxDepth } }
    }
    Write-StepResult -Path (Join-Path $resultsDir ("step-census-{0}.json" -f $Label)) `
        -Step ("uia census (guest): {0}" -f $Label) -Status $(if ($wins -gt 0 -and $elems -gt 0) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("{0} window(s), {1} element(s), {2} named, max depth {3}; see census-{4}.json" -f $wins, $elems, $named, $depth, $Label) `
        -Data @{ artifact = ("census-{0}.json" -f $Label); session = Get-SessionFacts }
}

# --- Build the simulated desktop app -------------------------------------
$mockExe = Join-Path $work 'SimDesktop.exe'
try {
    $csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    & $csc /nologo /target:winexe /out:$mockExe /r:System.Windows.Forms.dll /r:System.Drawing.dll `
        (Join-Path $harness 'mock\SimDesktop.cs') | Out-Null
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-mock-build.json') -Step 'simulated desktop build (guest)' `
        -Status $(if (Test-Path $mockExe) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("csc exit={0}; exe present={1}" -f $LASTEXITCODE, (Test-Path $mockExe)) -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-mock-build.json') -Step 'simulated desktop build (guest)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

# --- RustDesk in the guest -------------------------------------------------
$rdExe = Join-Path $payloadDir 'installers\rustdesk.exe'
try {
    $p = Start-Process -FilePath $rdExe -ArgumentList '--silent-install' -PassThru
    $exited = $p.WaitForExit(180000)
    $installExit = if ($exited) { $p.ExitCode } else { -1 }
    Start-Sleep -Seconds 5
    $installed = 'C:\Program Files\RustDesk\RustDesk.exe'
    if (Test-Path $installed) {
        Start-Process -FilePath $installed | Out-Null
        Start-Sleep -Seconds 12
    }
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-rustdesk-install.json') -Step 'rustdesk install (guest)' `
        -Status $(if (Test-Path $installed) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("installer exited={0} exit={1}; exe present={2}" -f $exited, $installExit, (Test-Path $installed)) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-rustdesk-install.json') -Step 'rustdesk install (guest)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

# --- Horizon Client in the guest -------------------------------------------
$hzExe = Join-Path $payloadDir 'installers\horizon.exe'
$hzClient = $null
try {
    $p = Start-Process -FilePath $hzExe -ArgumentList '/quiet /norestart' -PassThru
    $done = $p.WaitForExit(1200000)
    if (-not $done) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    $candidates = @(
        'C:\Program Files\Omnissa\Omnissa Horizon Client\horizon-client.exe',
        'C:\Program Files\VMware\VMware Horizon View Client\vmware-view.exe'
    )
    $hzClient = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $hzClient) {
        $f = Get-ChildItem 'C:\Program Files' -Recurse -Include 'horizon-client.exe','vmware-view.exe' `
            -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($f) { $hzClient = $f.FullName }
    }
    if ($hzClient) {
        Start-Process -FilePath $hzClient | Out-Null
        Start-Sleep -Seconds 20
    }
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-horizon-install.json') -Step 'horizon client install (guest)' `
        -Status $(if ($hzClient) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("installer finished={0} exit={1}; client exe={2}" -f $done, $(if ($done) { $p.ExitCode } else { -1 }), $hzClient) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest-horizon-install.json') -Step 'horizon client install (guest)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

# --- Census + keyboard pass in the guest -----------------------------------
$mockProc = $null
if (Test-Path $mockExe) { $mockProc = Start-Process -FilePath $mockExe -PassThru; Start-Sleep -Seconds 4 }
$np = Start-Process -FilePath 'notepad.exe' -PassThru
Start-Sleep -Seconds 4

Invoke-GuestCensus -Label 'notepad' -ProcessNames @('notepad') -AbsentReason 'notepad process not running in guest'
Invoke-GuestCensus -Label 'rustdesk' -ProcessNames @('rustdesk') -AbsentReason 'rustdesk process not running in guest'
Invoke-GuestCensus -Label 'horizon-client' -ProcessNames @('horizon-client','vmware-view') -AbsentReason 'horizon client process not running in guest'
Invoke-GuestCensus -Label 'simulated-desktop' -ProcessNames @('SimDesktop') -AbsentReason 'simulated desktop process not running in guest'

if (Test-Path $mockExe) {
    & (Join-Path $harness 'keyboard-pass.ps1') -MockExe $mockExe -WorkDir $work `
        -ResultsDir $resultsDir -Prefix 'guest' | Out-Null
} else {
    Write-StepResult -Path (Join-Path $resultsDir 'step-keyboard-guest.json') -Step 'keyboard-only pass (guest)' `
        -Status 'NOT_RUN' -Evidence 'simulated desktop app failed to build in guest' -Data @{ session = Get-SessionFacts }
}

if ($np) { Stop-Process -Id $np.Id -Force -ErrorAction SilentlyContinue }
if ($mockProc) { Stop-Process -Id $mockProc.Id -Force -ErrorAction SilentlyContinue }

# --- Done flag + shutdown ---------------------------------------------------
Set-Content -Path (Join-Path $resultsDir 'guest-done.txt') -Value (Get-Date).ToString('o') -Encoding ASCII
Set-Content -Path (Join-Path $work 'guest-done.txt') -Value 'done' -Encoding ASCII
Start-Sleep -Seconds 5
& shutdown.exe /s /t 15 /f
