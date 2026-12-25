# Census driver: compile + launch the simulated desktop app, launch Notepad,
# then run the UIA census for each target window (Notepad, RustDesk, Horizon
# Client, simulated desktop) and the keyboard-only pass. Each target gets
# its own step result; a target whose process is absent is NOT_RUN, never
# silently skipped. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')

$root = Split-Path -Parent $PSScriptRoot
$mockDir = Join-Path $env:TEMP 'rdte-mock'
New-Item -ItemType Directory -Force -Path $mockDir | Out-Null
$mockExe = Join-Path $mockDir 'SimDesktop.exe'

# Compile the simulated desktop app with the in-box .NET Framework compiler.
try {
    $csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    & $csc /nologo /target:winexe /out:$mockExe /r:System.Windows.Forms.dll /r:System.Drawing.dll `
        (Join-Path $root 'harness\mock\SimDesktop.cs') | Out-Null
    Write-StepResult -Path (Join-Path $ResultsDir 'step-mock-build.json') -Step 'simulated desktop build' `
        -Status $(if (Test-Path $mockExe) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("csc exit={0}; exe present={1}" -f $LASTEXITCODE, (Test-Path $mockExe)) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-mock-build.json') -Step 'simulated desktop build' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

$mockProc = $null
if (Test-Path $mockExe) {
    $mockProc = Start-Process -FilePath $mockExe -PassThru
    Start-Sleep -Seconds 4
}
$np = Start-Process -FilePath 'notepad.exe' -PassThru
Start-Sleep -Seconds 4

function Invoke-Census {
    param([string]$Label, [string[]]$ProcessNames, [string]$AbsentReason)
    $outFile = Join-Path $ResultsDir ("census-{0}.json" -f $Label)
    $present = @()
    foreach ($n in $ProcessNames) { $present += @(Get-Process -Name $n -ErrorAction SilentlyContinue) }
    if ($present.Count -eq 0) {
        Write-StepResult -Path (Join-Path $ResultsDir ("step-census-{0}.json" -f $Label)) `
            -Step ("uia census: {0}" -f $Label) -Status 'NOT_RUN' -Evidence $AbsentReason `
            -Data @{ session = Get-SessionFacts }
        return
    }
    & (Join-Path $root 'harness\uia-census.ps1') -ProcessNames $ProcessNames -OutFile $outFile | Out-Null
    $c = $null
    try { $c = Get-Content $outFile -Raw | ConvertFrom-Json } catch {}
    $wins = 0; $elems = 0; $named = 0; $depth = 0
    if ($c) {
        $wins = @($c.windows).Count
        foreach ($w in @($c.windows)) { $elems += $w.elementCount; $named += $w.namedElements; if ($w.maxDepth -gt $depth) { $depth = $w.maxDepth } }
    }
    $status = if ($wins -gt 0 -and $elems -gt 0) { 'PASS' } else { 'FAIL' }
    Write-StepResult -Path (Join-Path $ResultsDir ("step-census-{0}.json" -f $Label)) `
        -Step ("uia census: {0}" -f $Label) -Status $status `
        -Evidence ("{0} window(s), {1} element(s), {2} named, max depth {3}; see census-{4}.json" -f $wins, $elems, $named, $depth, $Label) `
        -Data @{ artifact = ("census-{0}.json" -f $Label); session = Get-SessionFacts }
}

Invoke-Census -Label 'notepad' -ProcessNames @('notepad') -AbsentReason 'notepad process not running'
Invoke-Census -Label 'rustdesk' -ProcessNames @('rustdesk') -AbsentReason 'rustdesk process not running (install step did not leave it running)'
$horizonNames = @('horizon-client', 'vmware-view')
Invoke-Census -Label 'horizon-client' -ProcessNames $horizonNames -AbsentReason 'horizon client process not running (install step did not leave it running)'
Invoke-Census -Label 'simulated-desktop' -ProcessNames @('SimDesktop') -AbsentReason 'simulated desktop process not running'

if (Test-Path $mockExe) {
    & (Join-Path $root 'harness\keyboard-pass.ps1') -MockExe $mockExe -WorkDir $mockDir `
        -ResultsDir $ResultsDir -Prefix 'host' | Out-Null
} else {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-keyboard-host.json') -Step 'keyboard-only pass (host)' `
        -Status 'NOT_RUN' -Evidence 'simulated desktop app failed to build' -Data @{ session = Get-SessionFacts }
}

if ($np) { Stop-Process -Id $np.Id -Force -ErrorAction SilentlyContinue }
if ($mockProc) { Stop-Process -Id $mockProc.Id -Force -ErrorAction SilentlyContinue }

exit 0
