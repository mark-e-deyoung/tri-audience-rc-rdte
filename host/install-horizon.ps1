# Install the real Omnissa Horizon Client from the publisher's own CDN
# (URL and SHA256 as published in the Windows Package Manager manifest for
# Omnissa.HorizonClient 8.20.1), verify SHA256, install silently, launch it.
# Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')

$stepFile = Join-Path $ResultsDir 'step-horizon-install.json'
$url = 'https://download3.omnissa.com/software/CART27FQ3_WIN_2609.1/Omnissa-Horizon-Client-2609-8.20.1-47112793152.exe'
$sha = 'B91010487B466E9F97F3EE066584E2EEA4C059958C3D4C874AE402F6C8DDFAAD'
$exe = Join-Path $env:TEMP 'Omnissa-Horizon-Client-2609.exe'
try {
    & curl.exe -sSL --retry 3 -o $exe $url
    if (-not (Test-Hash -Path $exe -ExpectedSha256 $sha)) {
        Write-StepResult -Path $stepFile -Step 'horizon client install' -Status 'FAIL' `
            -Evidence 'downloaded installer failed SHA256 verification; not executed' `
            -Data @{ url = $url; provenance = 'publisher CDN (download3.omnissa.com), hash from winget manifest' }
        return
    }
    $p = Start-Process -FilePath $exe -ArgumentList '/quiet /norestart' -PassThru
    $done = $p.WaitForExit(1500000)
    if (-not $done) {
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
        Write-StepResult -Path $stepFile -Step 'horizon client install' -Status 'FAIL' `
            -Evidence 'installer did not exit within 25 minutes; killed' `
            -Data @{ url = $url; provenance = 'publisher CDN (download3.omnissa.com)' }
        return
    }
    $candidates = @(
        'C:\Program Files\Omnissa\Omnissa Horizon Client\horizon-client.exe',
        'C:\Program Files\VMware\VMware Horizon View Client\vmware-view.exe'
    )
    $client = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $client) {
        $found = Get-ChildItem 'C:\Program Files' -Recurse -Include 'horizon-client.exe','vmware-view.exe' `
            -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $client = $found.FullName }
    }
    $procNames = @()
    if ($client) {
        $proc = Start-Process -FilePath $client -PassThru
        Start-Sleep -Seconds 20
        $procNames = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -match 'horizon|vmware-view' } |
            ForEach-Object { $_.ProcessName } | Select-Object -Unique)
    }
    Write-StepResult -Path $stepFile -Step 'horizon client install' `
        -Status $(if ($client) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("sha256 verified; installer exit={0}; client exe={1}; running processes: {2}" -f `
            $p.ExitCode, $client, ($procNames -join ', ')) `
        -Data @{ url = $url; sha256 = $sha; clientExe = $client; clientProcesses = $procNames
                 provenance = 'publisher CDN (download3.omnissa.com), hash from winget manifest'
                 session = Get-SessionFacts }
} catch {
    Write-StepResult -Path $stepFile -Step 'horizon client install' -Status 'FAIL' `
        -Evidence ("exception: {0}" -f $_.Exception.Message) `
        -Data @{ url = $url; provenance = 'publisher CDN (download3.omnissa.com)'; session = Get-SessionFacts }
}

exit 0
