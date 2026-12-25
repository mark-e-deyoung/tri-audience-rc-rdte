# Nested-VM host driver: build a real Windows desktop inside the runner
# with Hyper-V, install Windows 11 (evaluation) unattended into it, let the
# in-guest harness run at first logon, and collect its structured results
# from the payload volume. The guest has no network adapter; everything it
# needs arrives on the payload VHD. The guest admin password is generated
# here, in-job, and never leaves the job. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'harness\lib.ps1')

New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null
$base = $env:RUNNER_TEMP
if (-not $base) { $base = $env:TEMP }
$work = Join-Path $base 'rdte-vm'
New-Item -ItemType Directory -Force -Path $work | Out-Null

$RUSTDESK_URL = 'https://github.com/rustdesk/rustdesk/releases/download/1.5.4/rustdesk-1.5.4-x86_64.exe'
$RUSTDESK_SHA = '9661a978cf138453dfffd6db3140fd5a8775a66c98bc676d247db576388673e0'
$HORIZON_URL  = 'https://download3.omnissa.com/software/CART27FQ3_WIN_2609.1/Omnissa-Horizon-Client-2609-8.20.1-47112793152.exe'
$HORIZON_SHA  = 'B91010487B466E9F97F3EE066584E2EEA4C059958C3D4C874AE402F6C8DDFAAD'
$FIDO_URL     = 'https://raw.githubusercontent.com/pbatard/Fido/v1.72/Fido.ps1'
$FIDO_SHA     = '89a26b4a8be2721e610ba3f563ec44024e6cf7975938ee5b61d624d2bfbf4643'

function Fail-And-Exit {
    param([string]$Step, [string]$File, [string]$Evidence, [hashtable]$Data)
    Write-StepResult -Path (Join-Path $ResultsDir $File) -Step $Step -Status 'FAIL' -Evidence $Evidence -Data $Data
    exit 0
}

# ---------- 1. Hyper-V host readiness --------------------------------------
$hostFile = 'step-vm-host.json'
try {
    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue)) {
        $r = Enable-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V-All' -NoRestart
        if ($r.RestartNeeded) {
            Fail-And-Exit 'hyper-v host readiness' $hostFile `
                'Hyper-V feature enable requires a host restart, which a CI job cannot perform' `
                @{ session = Get-SessionFacts }
        }
    }
    $vmHost = Get-VMHost -ErrorAction Stop
    Write-StepResult -Path (Join-Path $ResultsDir $hostFile) -Step 'hyper-v host readiness' -Status 'PASS' `
        -Evidence ("Hyper-V host accessible; logical processors={0}; memory GB={1}" -f `
            $vmHost.LogicalProcessorCount, [math]::Round($vmHost.MemoryCapacity / 1GB, 1)) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'hyper-v host readiness' $hostFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 2. Evaluation ISO via Fido --------------------------------------
$isoFile = 'step-vm-iso.json'
$isoPath = Join-Path $work 'win11-eval.iso'
$imageName = $null
try {
    $fido = Join-Path $work 'Fido.ps1'
    & curl.exe -sSL --retry 3 -o $fido $FIDO_URL
    if (-not (Test-Hash -Path $fido -ExpectedSha256 $FIDO_SHA)) {
        Fail-And-Exit 'evaluation iso acquisition' $isoFile 'Fido script failed SHA256 verification; not executed' @{ session = Get-SessionFacts }
    }
    $fidoOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fido -Win 11 -Lang English -Arch x64 -GetUrl 2>&1 | Out-String
    $isoUrl = ($fidoOut -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^https://' } | Select-Object -First 1)
    if (-not $isoUrl) {
        Fail-And-Exit 'evaluation iso acquisition' $isoFile 'Fido did not return a download URL' @{ fidoOutputTail = $fidoOut.Substring([math]::Max(0, $fidoOut.Length - 400)); session = Get-SessionFacts }
    }
    $isoHost = ([uri]$isoUrl).Host
    & curl.exe -sSL --retry 3 -o $isoPath $isoUrl
    if (-not (Test-Path $isoPath)) {
        Fail-And-Exit 'evaluation iso acquisition' $isoFile 'ISO download produced no file' @{ downloadHost = $isoHost; session = Get-SessionFacts }
    }
    $isoHash = (Get-FileHash $isoPath -Algorithm SHA256).Hash
    $isoSize = (Get-Item $isoPath).Length

    $img = Mount-DiskImage -ImagePath $isoPath -PassThru
    Start-Sleep -Seconds 3
    $letter = ($img | Get-Volume).DriveLetter
    $wimPath = $null
    foreach ($cand in @('install.wim', 'install.esd')) {
        $p = "${letter}:\sources\$cand"
        if (Test-Path $p) { $wimPath = $p; break }
    }
    $names = @()
    $dismOut = ''
    if ($wimPath) {
        $dismOut = & dism.exe /Get-WimInfo /WimFile:$wimPath 2>&1 | Out-String
        foreach ($line in ($dismOut -split "`n")) {
            if ($line -match 'Name\s*:\s*(.+?)\s*$') { $names += $Matches[1].Trim() }
        }
    }
    Dismount-DiskImage -ImagePath $isoPath | Out-Null
    $imageName = $names | Where-Object { $_ -match 'Enterprise Evaluation' } | Select-Object -First 1
    if (-not $imageName) { $imageName = $names | Where-Object { $_ -match 'Enterprise' } | Select-Object -First 1 }
    if (-not $imageName) { $imageName = $names | Where-Object { $_ -match 'Pro' } | Select-Object -First 1 }
    if (-not $imageName -and $names.Count -gt 0) { $imageName = $names[0] }
    if (-not $imageName) {
        Fail-And-Exit 'evaluation iso acquisition' $isoFile 'no installable image name found in the install image' `
            @{ downloadHost = $isoHost; isoSha256 = $isoHash; driveLetter = "$letter"; wimPath = $wimPath
               dismTail = (($dismOut -split "`n" | Select-Object -Last 12) -join ' | ')
               session = Get-SessionFacts }
    }
    Write-StepResult -Path (Join-Path $ResultsDir $isoFile) -Step 'evaluation iso acquisition' -Status 'PASS' `
        -Evidence ("ISO from {0}: {1} bytes, sha256 {2}; selected image '{3}' of {4} in install.wim" -f `
            $isoHost, $isoSize, $isoHash, $imageName, $names.Count) `
        -Data @{ downloadHost = $isoHost; isoBytes = $isoSize; isoSha256 = $isoHash; imageName = $imageName; allImages = $names; session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'evaluation iso acquisition' $isoFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 3. Payload VHD + VM build ---------------------------------------
$buildFile = 'step-vm-build.json'
$guestPw = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 20 | ForEach-Object { [char]$_ })
$payloadVhd = Join-Path $work 'payload.vhdx'
try {
    $stage = Join-Path $work 'payload-stage'
    New-Item -ItemType Directory -Force -Path (Join-Path $stage 'payload\installers') | Out-Null
    Copy-Item -Recurse -Force (Join-Path $repo 'harness') (Join-Path $stage 'payload\harness')
    Copy-Item -Force (Join-Path $repo 'guest\guest-run.ps1') (Join-Path $stage 'payload\guest-run.ps1')

    $rd = Join-Path $stage 'payload\installers\rustdesk.exe'
    & curl.exe -sSL --retry 3 -o $rd $RUSTDESK_URL
    if (-not (Test-Hash -Path $rd -ExpectedSha256 $RUSTDESK_SHA)) { throw 'rustdesk installer hash mismatch for payload' }
    $hz = Join-Path $stage 'payload\installers\horizon.exe'
    & curl.exe -sSL --retry 3 -o $hz $HORIZON_URL
    if (-not (Test-Hash -Path $hz -ExpectedSha256 $HORIZON_SHA)) { throw 'horizon installer hash mismatch for payload' }

    $unattend = Get-Content (Join-Path $repo 'guest\autounattend.xml') -Raw
    $unattend = $unattend.Replace('__IMAGE_NAME__', $imageName).Replace('__GUEST_PW__', $guestPw)
    Set-Content -Path (Join-Path $stage 'autounattend.xml') -Value $unattend -Encoding UTF8

    New-VHD -Path $payloadVhd -SizeBytes 3GB -Dynamic | Out-Null
    Mount-VHD -Path $payloadVhd | Out-Null
    $diskNum = (Get-VHD -Path $payloadVhd).DiskNumber
    if ($null -eq $diskNum) { throw 'payload VHD mounted but DiskNumber unavailable' }
    Initialize-Disk -Number $diskNum -PartitionStyle GPT | Out-Null
    $part = New-Partition -DiskNumber $diskNum -UseMaximumSize -AssignDriveLetter
    Format-Volume -Partition $part -FileSystem NTFS -NewFileSystemLabel 'PAYLOAD' -Confirm:$false | Out-Null
    $rootLetter = $part.DriveLetter
    Copy-Item -Recurse -Force (Join-Path $stage '*') ("${rootLetter}:\")
    Dismount-VHD -Path $payloadVhd

    $sysVhd = Join-Path $work 'guest-system.vhdx'
    New-VHD -Path $sysVhd -SizeBytes 64GB -Dynamic | Out-Null
    $vm = New-VM -Name 'rdte-guest' -Generation 2 -MemoryStartupBytes 6GB -VHDPath $sysVhd -Path $work
    Set-VMProcessor -VMName 'rdte-guest' -Count 2
    Set-VMMemory -VMName 'rdte-guest' -DynamicMemoryEnabled $false
    Set-VM -Name 'rdte-guest' -CheckpointType Disabled
    Set-VMFirmware -VMName 'rdte-guest' -EnableSecureBoot Off
    $dvd = Add-VMDvdDrive -VMName 'rdte-guest' -Path $isoPath -PassThru
    Add-VMHardDiskDrive -VMName 'rdte-guest' -Path $payloadVhd | Out-Null
    Set-VMFirmware -VMName 'rdte-guest' -FirstBootDevice $dvd

    Write-StepResult -Path (Join-Path $ResultsDir $buildFile) -Step 'guest vm build' -Status 'PASS' `
        -Evidence ("VM rdte-guest created: gen2, 2 vCPU, 6 GB, image '{0}'; payload VHD carries harness + both installers (hashes verified)" -f $imageName) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'guest vm build' $buildFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 4. Run the guest, wait, collect ----------------------------------
$runFile = 'step-vm-guest.json'
try {
    Start-VM -Name 'rdte-guest'
    $secPw = ConvertTo-SecureString $guestPw -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential('.\rdte-admin', $secPw)
    $deadline = (Get-Date).AddMinutes(150)
    $startedAt = Get-Date
    $doneSeen = $false
    $lastState = ''
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 60
        $vmNow = Get-VM -Name 'rdte-guest'
        $lastState = $vmNow.State.ToString()
        if ($vmNow.State -eq 'Off') { break }
        try {
            $sess = New-PSSession -VMName 'rdte-guest' -Credential $cred -ErrorAction Stop
            $doneSeen = Invoke-Command -Session $sess -ScriptBlock { Test-Path 'C:\rdte\guest-done.txt' }
            Remove-PSSession $sess
            if ($doneSeen) { break }
        } catch {}
        Write-Host ("guest wait: state={0} elapsed={1} min" -f $lastState, [int]((Get-Date) - $startedAt).TotalMinutes)
    }
    $vmEnd = Get-VM -Name 'rdte-guest'
    if ($vmEnd.State -ne 'Off') { Stop-VM -Name 'rdte-guest' -TurnOff -Force }
    Start-Sleep -Seconds 10

    Mount-VHD -Path $payloadVhd -ReadOnly | Out-Null
    Start-Sleep -Seconds 3
    $vol = Get-Volume | Where-Object { $_.FileSystemLabel -eq 'PAYLOAD' } | Select-Object -First 1
    $guestResults = Join-Path $ResultsDir 'guest'
    New-Item -ItemType Directory -Force -Path $guestResults | Out-Null
    $collected = 0
    if ($vol -and $vol.DriveLetter) {
        $src = ("{0}:\results" -f $vol.DriveLetter)
        if (Test-Path $src) {
            Copy-Item -Recurse -Force (Join-Path $src '*') $guestResults
            $collected = @(Get-ChildItem $guestResults -File).Count
            foreach ($f in @(Get-ChildItem $guestResults -Filter 'step-*.json')) {
                Copy-Item -Force $f.FullName (Join-Path $ResultsDir $f.Name)
            }
            foreach ($f in @(Get-ChildItem $guestResults -Filter 'census-*.json')) {
                Copy-Item -Force $f.FullName (Join-Path $ResultsDir $f.Name)
            }
            foreach ($f in @(Get-ChildItem $guestResults -Filter 'keyboard-*.json')) {
                Copy-Item -Force $f.FullName (Join-Path $ResultsDir $f.Name)
            }
        }
    }
    Dismount-VHD -Path $payloadVhd

    $guestSummary = $null
    $gsPath = Join-Path $guestResults 'step-guest-session.json'
    if (Test-Path $gsPath) { $guestSummary = 'guest session result present' }
    $status = if ($collected -gt 0) { 'PASS' } else { 'FAIL' }
    Write-StepResult -Path (Join-Path $ResultsDir $runFile) -Step 'guest execution + collection' -Status $status `
        -Evidence ("guest done flag seen via PowerShell Direct: {0}; final VM state before collect: {1}; {2} result file(s) collected from payload volume" -f `
            $doneSeen, $lastState, $collected) `
        -Data @{ guestDoneSeen = $doneSeen; collectedFiles = $collected; session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir $runFile) -Step 'guest execution + collection' -Status 'FAIL' `
        -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}
exit 0
