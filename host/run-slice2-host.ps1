# Slice-2 host driver: WS2 companion prototype (host tier) + WS3 baseline
# census for comparison. RustDesk install + re-census are separate steps
# in the workflow. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')
$root = Split-Path -Parent $PSScriptRoot
New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null
$mockDir = Join-Path $env:TEMP 'rdte-mock2'
New-Item -ItemType Directory -Force -Path $mockDir | Out-Null
$mockExe = Join-Path $mockDir 'SimDesktop.exe'
try {
    $csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    & $csc /nologo /target:winexe /out:$mockExe /r:System.Windows.Forms.dll /r:System.Drawing.dll `
        (Join-Path $root 'harness\mock\SimDesktop.cs') | Out-Null
    Write-StepResult -Path (Join-Path $ResultsDir 'step-slice2-mock-build.json') -Step 'simulated desktop build (slice 2 host)' `
        -Status $(if (Test-Path $mockExe) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("csc exit={0}; exe present={1}" -f $LASTEXITCODE, (Test-Path $mockExe)) -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-slice2-mock-build.json') -Step 'simulated desktop build (slice 2 host)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}
if (Test-Path $mockExe) {
    # Direct census first (comparison baseline for the companion census).
    $proc = Start-Process -FilePath $mockExe -PassThru
    Start-Sleep -Seconds 4
    $directFile = Join-Path $ResultsDir 'census-simulated-desktop-direct.json'
    & (Join-Path $root 'harness\uia-census.ps1') -ProcessNames @('SimDesktop') -OutFile $directFile | Out-Null
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    # Companion server in its own process, same interactive session.
    $log = Join-Path $ResultsDir 'companion-server.log'
    $srv = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $root 'companion\companion-server.ps1'), '-LogFile', $log) -PassThru
    Start-Sleep -Seconds 5
    & (Join-Path $root 'companion\companion-driver.ps1') -MockExe $mockExe -ResultsDir $ResultsDir -DirectCensusFile $directFile | Out-Null
    # Shutdown companion.
    try {
        $client = New-Object System.Net.Sockets.TcpClient; $client.Connect('127.0.0.1', 47391)
        $s = $client.GetStream(); $w = New-Object System.IO.StreamWriter($s); $w.AutoFlush = $true
        $w.WriteLine('{"op":"shutdown"}'); Start-Sleep -Seconds 2; $client.Close()
    } catch {}
    if ($srv -and -not $srv.HasExited) { Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue }
} else {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-task.json') -Step 'companion semantic task (simulated desktop)' `
        -Status 'NOT_RUN' -Evidence 'simulated desktop failed to build' -Data @{ session = Get-SessionFacts }
}
exit 0
