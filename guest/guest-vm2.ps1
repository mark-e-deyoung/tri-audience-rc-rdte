# Nested-VM host driver, slice 2 (WS1 + WS2 guest variant).
# Changes vs slice 1, by design:
#   - The answer file travels on a payload ISO (the reliable Windows Setup
#     discovery path), not on a fixed VHD. A separate writable RESULTS
#     VHDX is the guest's return channel.
#   - The guest gets a network adapter this time: an internal Hyper-V
#     switch (host 192.168.250.1, guest 192.168.250.2) with a host NAT so
#     the guest can reach Windows Update for the OpenSSH capability.
#   - Telemetry checkpoints while waiting (VM state, heartbeat, PowerShell
#     Direct ready-probe) instead of one blind wait; on timeout, offline
#     Panther/setupact.log inspection of the guest system disk identifies
#     where Setup stopped.
#   - Once the guest signals ready, the companion semantic task is driven
#     from the host: SSH local forward if in-guest sshd answers,
#     PowerShell Direct as the fallback transport. The transport that
#     carried the traffic is recorded.
# The guest admin password and the SSH keypair are generated in-job and
# never leave the job. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'harness\lib.ps1')

New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null
$base = $env:RUNNER_TEMP
if (-not $base) { $base = $env:TEMP }
$work = Join-Path $base 'rdte-vm2'
New-Item -ItemType Directory -Force -Path $work | Out-Null

$FIDO_URL = 'https://raw.githubusercontent.com/pbatard/Fido/v1.72/Fido.ps1'
$FIDO_SHA = '89a26b4a8be2721e610ba3f563ec44024e6cf7975938ee5b61d624d2bfbf4643'
$VMNAME = 'rdte-guest2'
$GUEST_IP = '192.168.250.2'

function Fail-And-Exit {
    param([string]$Step, [string]$File, [string]$Evidence, [hashtable]$Data)
    Write-StepResult -Path (Join-Path $ResultsDir $File) -Step $Step -Status 'FAIL' -Evidence $Evidence -Data $Data
    exit 0
}

# ---------- 1. Hyper-V host readiness --------------------------------------
$hostFile = 'step-vm2-host.json'
try {
    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue)) {
        $r = Enable-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V-All' -NoRestart
        if ($r.RestartNeeded) {
            Fail-And-Exit 'hyper-v host readiness (slice 2)' $hostFile 'Hyper-V feature enable requires a host restart, which a CI job cannot perform' @{ session = Get-SessionFacts }
        }
    }
    $vmHost = Get-VMHost -ErrorAction Stop
    Write-StepResult -Path (Join-Path $ResultsDir $hostFile) -Step 'hyper-v host readiness (slice 2)' -Status 'PASS' `
        -Evidence ("Hyper-V host accessible; logical processors={0}; memory GB={1}" -f $vmHost.LogicalProcessorCount, [math]::Round($vmHost.MemoryCapacity / 1GB, 1)) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'hyper-v host readiness (slice 2)' $hostFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 2. Evaluation ISO via Fido --------------------------------------
$isoFile = 'step-vm2-iso.json'
$isoPath = Join-Path $work 'win11-eval.iso'
$imageName = $null
try {
    $fido = Join-Path $work 'Fido.ps1'
    & curl.exe -sSL --retry 3 -o $fido $FIDO_URL
    if (-not (Test-Hash -Path $fido -ExpectedSha256 $FIDO_SHA)) {
        Fail-And-Exit 'evaluation iso acquisition (slice 2)' $isoFile 'Fido script failed SHA256 verification; not executed' @{ session = Get-SessionFacts }
    }
    $fidoOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $fido -Win 11 -Lang English -Arch x64 -GetUrl 2>&1 | Out-String
    $isoUrl = ($fidoOut -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^https://' } | Select-Object -First 1)
    if (-not $isoUrl) {
        Fail-And-Exit 'evaluation iso acquisition (slice 2)' $isoFile 'Fido did not return a download URL' @{ session = Get-SessionFacts }
    }
    $isoHost = ([uri]$isoUrl).Host
    & curl.exe -sSL --retry 3 -o $isoPath $isoUrl
    if (-not (Test-Path $isoPath)) {
        Fail-And-Exit 'evaluation iso acquisition (slice 2)' $isoFile 'ISO download produced no file' @{ downloadHost = $isoHost; session = Get-SessionFacts }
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
        Fail-And-Exit 'evaluation iso acquisition (slice 2)' $isoFile 'no installable image name found in the install image' @{ downloadHost = $isoHost; isoSha256 = $isoHash; session = Get-SessionFacts }
    }
    Write-StepResult -Path (Join-Path $ResultsDir $isoFile) -Step 'evaluation iso acquisition (slice 2)' -Status 'PASS' `
        -Evidence ("ISO from {0}: {1} bytes, sha256 {2}; selected image '{3}' of {4}" -f $isoHost, $isoSize, $isoHash, $imageName, $names.Count) `
        -Data @{ downloadHost = $isoHost; isoBytes = $isoSize; isoSha256 = $isoHash; imageName = $imageName; allImages = $names; session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'evaluation iso acquisition (slice 2)' $isoFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 3. Payload ISO + RESULTS VHDX + VM build -------------------------
$buildFile = 'step-vm2-build.json'
$guestPw = -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 20 | ForEach-Object { [char]$_ })
$payloadIso = Join-Path $work 'rdte-payload.iso'
$resultsVhd = Join-Path $work 'results.vhdx'
$sysVhd = Join-Path $work 'guest-system.vhdx'
$sshKey = Join-Path $work 'rdte-guest-key'
try {
    & "$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" -t ed25519 -N '' -f $sshKey -q
    if (-not (Test-Path ($sshKey + '.pub'))) { throw 'ssh-keygen did not produce a keypair' }

    $stage = Join-Path $work 'payload-stage'
    New-Item -ItemType Directory -Force -Path (Join-Path $stage 'payload\ssh') | Out-Null
    Copy-Item -Recurse -Force (Join-Path $repo 'harness') (Join-Path $stage 'payload\harness')
    Copy-Item -Recurse -Force (Join-Path $repo 'companion') (Join-Path $stage 'payload\companion')
    Copy-Item -Force (Join-Path $repo 'guest\guest-run2.ps1') (Join-Path $stage 'payload\guest-run2.ps1')
    Copy-Item -Force ($sshKey + '.pub') (Join-Path $stage 'payload\ssh\rdte-guest.pub')

    $unattend = Get-Content (Join-Path $repo 'guest\autounattend.xml') -Raw
    $unattend = $unattend.Replace('__IMAGE_NAME__', $imageName).Replace('__GUEST_PW__', $guestPw)
    $unattend = $unattend.Replace('guest-run.ps1', 'guest-run2.ps1')
    $unattend = $unattend.Replace('no network adapter attached', 'an internal-switch adapter attached (slice 2)')
    Set-Content -Path (Join-Path $stage 'Autounattend.xml') -Value $unattend -Encoding UTF8

    # Payload ISO: oscdimg (ADK) preferred; IMAPI2 COM as fallback.
    $isoMethod = $null
    $oscdimg = @(
        'C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe',
        'C:\Program Files (x86)\Windows Kits\10\Deployment Tools\amd64\Oscdimg\oscdimg.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $oscdimg) { $c = Get-Command oscdimg.exe -ErrorAction SilentlyContinue; if ($c) { $oscdimg = $c.Source } }
    if ($oscdimg) {
        & $oscdimg -n -m -o -lRDTEPAYLOAD $stage $payloadIso | Out-Null
        if (Test-Path $payloadIso) { $isoMethod = "oscdimg: $oscdimg" }
    }
    if (-not (Test-Path $payloadIso)) {
        $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        $fsi.FileSystemsToCreate = 3
        $fsi.VolumeName = 'RDTEPAYLOAD'
        $fsi.Root.AddTree($stage, $false)
        $resultImage = $fsi.CreateResultImage()
        # The result ImageStream is a raw COM IStream; PowerShell cannot
        # call methods on __ComObject, so copy it out through a typed C#
        # bridge (ComTypes.IStream).
        if (-not ('StreamCopyBridge' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.IO;
public static class StreamCopyBridge
{
    public static long Copy(object comStream, string path)
    {
        var s = (System.Runtime.InteropServices.ComTypes.IStream)comStream;
        long total = 0;
        using (var fs = File.Create(path))
        {
            byte[] buffer = new byte[65536];
            IntPtr pcbRead = System.Runtime.InteropServices.Marshal.AllocHGlobal(4);
            try
            {
                while (true)
                {
                    System.Runtime.InteropServices.Marshal.WriteInt32(pcbRead, 0);
                    s.Read(buffer, buffer.Length, pcbRead);
                    int got = System.Runtime.InteropServices.Marshal.ReadInt32(pcbRead);
                    if (got <= 0) break;
                    fs.Write(buffer, 0, got);
                    total += got;
                }
            }
            finally { System.Runtime.InteropServices.Marshal.FreeHGlobal(pcbRead); }
        }
        return total;
    }
}
'@
        }
        [void][StreamCopyBridge]::Copy($resultImage.ImageStream, $payloadIso)
        if (Test-Path $payloadIso) { $isoMethod = 'IMAPI2 COM (MsftFileSystemImage, typed stream bridge)' }
    }
    if (-not (Test-Path $payloadIso)) { throw 'payload ISO creation failed by both oscdimg and IMAPI2 routes' }
    $payloadIsoHash = (Get-FileHash $payloadIso -Algorithm SHA256).Hash

    # RESULTS VHDX (guest return channel).
    New-VHD -Path $resultsVhd -SizeBytes 2GB -Dynamic | Out-Null
    Mount-VHD -Path $resultsVhd | Out-Null
    $diskNum = (Get-VHD -Path $resultsVhd).DiskNumber
    if ($null -eq $diskNum) { throw 'results VHD mounted but DiskNumber unavailable' }
    Initialize-Disk -Number $diskNum -PartitionStyle GPT | Out-Null
    $part = New-Partition -DiskNumber $diskNum -UseMaximumSize -AssignDriveLetter
    Format-Volume -Partition $part -FileSystem NTFS -NewFileSystemLabel 'RESULTS' -Confirm:$false | Out-Null
    Dismount-VHD -Path $resultsVhd

    # Internal switch + host address + NAT (guest egress for FOD).
    $switchName = 'rdte-internal'
    if (-not (Get-VMSwitch -Name $switchName -ErrorAction SilentlyContinue)) {
        New-VMSwitch -Name $switchName -SwitchType Internal | Out-Null
    }
    $hostAdapter = Get-NetAdapter | Where-Object { $_.Name -like "*$switchName*" } | Select-Object -First 1
    $natNote = 'not attempted'
    if ($hostAdapter) {
        $hasIp = Get-NetIPAddress -InterfaceIndex $hostAdapter.ifIndex -IPAddress '192.168.250.1' -ErrorAction SilentlyContinue
        if (-not $hasIp) { New-NetIPAddress -InterfaceIndex $hostAdapter.ifIndex -IPAddress '192.168.250.1' -PrefixLength 24 | Out-Null }
        try {
            if (-not (Get-NetNat -Name 'rdte-nat' -ErrorAction SilentlyContinue)) {
                New-NetNat -Name 'rdte-nat' -InternalIPInterfaceAddressPrefix '192.168.250.0/24' | Out-Null
            }
            $natNote = 'rdte-nat active for 192.168.250.0/24'
        } catch { $natNote = "New-NetNat failed: $($_.Exception.Message)" }
    }

    New-VHD -Path $sysVhd -SizeBytes 64GB -Dynamic | Out-Null
    $vm = New-VM -Name $VMNAME -Generation 2 -MemoryStartupBytes 6GB -VHDPath $sysVhd -Path $work
    Set-VMProcessor -VMName $VMNAME -Count 2
    Set-VMMemory -VMName $VMNAME -DynamicMemoryEnabled $false
    Set-VM -Name $VMNAME -CheckpointType Disabled
    Set-VMFirmware -VMName $VMNAME -EnableSecureBoot Off
    $dvd = Add-VMDvdDrive -VMName $VMNAME -Path $isoPath -PassThru
    Add-VMDvdDrive -VMName $VMNAME -Path $payloadIso | Out-Null
    Add-VMHardDiskDrive -VMName $VMNAME -Path $resultsVhd | Out-Null
    Add-VMNetworkAdapter -VMName $VMNAME -SwitchName $switchName | Out-Null
    Set-VMFirmware -VMName $VMNAME -FirstBootDevice $dvd

    Write-StepResult -Path (Join-Path $ResultsDir $buildFile) -Step 'guest vm build (slice 2)' -Status 'PASS' `
        -Evidence ("VM {0}: gen2, 2 vCPU, 6 GB, image '{1}'; payload ISO via {2} (sha256 {3}); RESULTS VHDX attached; internal switch '{4}' + NAT: {5}" -f `
            $VMNAME, $imageName, $isoMethod, $payloadIsoHash, $switchName, $natNote) `
        -Data @{ payloadIsoMethod = $isoMethod; payloadIsoSha256 = $payloadIsoHash; nat = $natNote; session = Get-SessionFacts }
} catch {
    Fail-And-Exit 'guest vm build (slice 2)' $buildFile ("exception: {0}" -f $_.Exception.Message) @{ session = Get-SessionFacts }
}

# ---------- 4. Run, telemetry, drive, collect --------------------------------
$runFile = 'step-vm2-guest.json'
$telemetryFile = Join-Path $ResultsDir 'vm-telemetry.jsonl'
$readySeen = $false
$transport = 'none'
$driverDir = Join-Path $ResultsDir 'guest-companion'
New-Item -ItemType Directory -Force -Path $driverDir | Out-Null
try {
    Start-VM -Name $VMNAME
    $secPw = ConvertTo-SecureString $guestPw -AsPlainText -Force
    $cred = New-Object System.Management.Automation.PSCredential('.\rdte-admin', $secPw)
    $deadline = (Get-Date).AddMinutes(150)
    $startedAt = Get-Date
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 45
        $vmNow = Get-VM -Name $VMNAME
        $hb = $null
        try { $hb = (Get-VMIntegrationService -VMName $VMNAME | Where-Object { $_.Name -eq 'Heartbeat' }).PrimaryStatusDescription } catch {}
        $probe = 'no-session'
        try {
            $sess = New-PSSession -VMName $VMNAME -Credential $cred -ErrorAction Stop
            $probe = Invoke-Command -Session $sess -ScriptBlock {
                if (Test-Path 'C:\rdte\guest-ready.json') { 'ready' } else { 'os-up-no-ready' }
            }
            Remove-PSSession $sess
            if ($probe -eq 'ready') { $readySeen = $true }
        } catch { $probe = 'no-session' }
        $line = [ordered]@{ at = (Get-Date).ToString('o'); elapsedMin = [int]((Get-Date) - $startedAt).TotalMinutes; state = $vmNow.State.ToString(); heartbeat = $hb; psDirect = $probe }
        Add-Content -Path $telemetryFile -Value ($line | ConvertTo-Json -Compress) -Encoding UTF8
        Write-Host ("guest2 wait: state={0} heartbeat={1} psdirect={2} elapsed={3} min" -f $vmNow.State, $hb, $probe, $line.elapsedMin)
        if ($readySeen) { break }
        if ($vmNow.State -eq 'Off') { break }
    }

    if ($readySeen) {
        # --- Transport selection: SSH first, PowerShell Direct fallback ---
        $sshExe = "$env:WINDIR\System32\OpenSSH\ssh.exe"
        $sshOk = $false; $sshEvidence = ''
        try {
            $tcp = Test-NetConnection -ComputerName $GUEST_IP -Port 22 -InformationLevel Quiet -WarningAction SilentlyContinue
            if ($tcp) {
                $who = & $sshExe -i $sshKey -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o BatchMode=yes -o ConnectTimeout=15 `
                    "rdte-admin@$GUEST_IP" "powershell -NoProfile -Command whoami" 2>&1 | Out-String
                $sshOk = ($LASTEXITCODE -eq 0 -and $who -match 'rdte-admin')
                $sshEvidence = "tcp22=$tcp sshExit=$LASTEXITCODE whoami=$($who.Trim())"
            } else { $sshEvidence = 'tcp22 unreachable' }
        } catch { $sshEvidence = "exception: $($_.Exception.Message)" }

        if ($sshOk) {
            $transport = 'ssh-forward'
            $fwd = Start-Process -FilePath $sshExe -ArgumentList @('-N','-L','127.0.0.1:47391:127.0.0.1:47391','-i',$sshKey,'-o','StrictHostKeyChecking=no','-o','UserKnownHostsFile=NUL','-o','ExitOnForwardFailure=yes',"rdte-admin@$GUEST_IP") -PassThru -WindowStyle Hidden
            $portUp = $false
            for ($i = 0; $i -lt 15; $i++) {
                Start-Sleep -Seconds 2
                try { $c = New-Object System.Net.Sockets.TcpClient; $c.Connect('127.0.0.1', 47391); $portUp = $c.Connected; $c.Close() } catch {}
                if ($portUp) { break }
            }
            if ($portUp) {
                & (Join-Path $repo 'companion\companion-driver-remote.ps1') -ResultsDir $driverDir -Transport 'ssh-forward' | Out-Null
            } else {
                Write-StepResult -Path (Join-Path $driverDir 'step-companion-task-guest.json') -Step 'companion semantic task (guest, via companion protocol)' `
                    -Status 'FAIL' -Evidence 'ssh local forward did not open 127.0.0.1:47391 on the host' -Data @{ transport = 'ssh-forward' }
            }
            if ($fwd -and -not $fwd.HasExited) { Stop-Process -Id $fwd.Id -Force -ErrorAction SilentlyContinue }
        } else {
            $transport = 'powershell-direct'
            try {
                $sess = New-PSSession -VMName $VMNAME -Credential $cred -ErrorAction Stop
                Copy-Item -Path (Join-Path $repo 'companion\companion-driver-remote.ps1') -Destination 'C:\rdte\companion\' -ToSession $sess -Force
                Invoke-Command -Session $sess -ScriptBlock {
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\rdte\companion\companion-driver-remote.ps1' `
                        -ResultsDir 'C:\rdte\companion-results' -Transport 'powershell-direct'
                }
                Copy-Item -Path 'C:\rdte\companion-results\*' -Destination $driverDir -FromSession $sess -Recurse -Force -ErrorAction SilentlyContinue
                Remove-PSSession $sess
            } catch {
                Write-StepResult -Path (Join-Path $driverDir 'step-companion-task-guest.json') -Step 'companion semantic task (guest, via companion protocol)' `
                    -Status 'FAIL' -Evidence ("powershell-direct driver delivery failed: {0}" -f $_.Exception.Message) -Data @{ transport = 'powershell-direct' }
            }
        }
        Write-StepResult -Path (Join-Path $ResultsDir 'step-vm2-transport.json') -Step 'guest companion transport selection' -Status 'PASS' `
            -Evidence ("transport used: {0}; ssh probe: {1}" -f $transport, $sshEvidence) `
            -Data @{ transport = $transport; sshEvidence = $sshEvidence; session = Get-SessionFacts }
        foreach ($f in @('step-companion-task-guest.json','companion-driver-guest.json','companion-census-simulated-desktop-guest.json')) {
            $p = Join-Path $driverDir $f
            if (Test-Path $p) { Copy-Item -Force $p (Join-Path $ResultsDir $f) }
        }
        # Ask the guest to shut down; force off as backstop.
        try {
            $sess = New-PSSession -VMName $VMNAME -Credential $cred -ErrorAction Stop
            Invoke-Command -Session $sess -ScriptBlock { & shutdown.exe /s /t 5 /f }
            Remove-PSSession $sess
        } catch {}
        for ($i = 0; $i -lt 12; $i++) {
            Start-Sleep -Seconds 10
            if ((Get-VM -Name $VMNAME).State -eq 'Off') { break }
        }
    }
    $vmEnd = Get-VM -Name $VMNAME
    if ($vmEnd.State -ne 'Off') { Stop-VM -Name $VMNAME -TurnOff -Force; Start-Sleep -Seconds 10 }

    # --- Collect the RESULTS volume -----------------------------------------
    $guestResults = Join-Path $ResultsDir 'guest'
    New-Item -ItemType Directory -Force -Path $guestResults | Out-Null
    $collected = 0
    try {
        Mount-VHD -Path $resultsVhd -ReadOnly | Out-Null
        Start-Sleep -Seconds 3
        $vol = Get-Volume | Where-Object { $_.FileSystemLabel -eq 'RESULTS' } | Select-Object -First 1
        if ($vol -and $vol.DriveLetter) {
            $src = ("{0}:\results" -f $vol.DriveLetter)
            if (Test-Path $src) {
                Copy-Item -Recurse -Force (Join-Path $src '*') $guestResults
                $collected = @(Get-ChildItem $guestResults -File).Count
                foreach ($f in @(Get-ChildItem $guestResults -Filter 'step-*.json')) { Copy-Item -Force $f.FullName (Join-Path $ResultsDir $f.Name) }
                if (Test-Path (Join-Path $guestResults 'guest-ready.json')) { Copy-Item -Force (Join-Path $guestResults 'guest-ready.json') (Join-Path $ResultsDir 'guest-ready.json') }
            }
        }
        Dismount-VHD -Path $resultsVhd
    } catch { Write-Host "results volume collect exception: $($_.Exception.Message)" }

    # --- Offline Setup diagnostics if the guest never became ready ----------
    if (-not $readySeen) {
        $diagDir = Join-Path $ResultsDir 'panther'
        New-Item -ItemType Directory -Force -Path $diagDir | Out-Null
        $diagNotes = @()
        try {
            Mount-VHD -Path $sysVhd -ReadOnly | Out-Null
            Start-Sleep -Seconds 3
            $winLetter = $null
            foreach ($v in @(Get-Volume | Where-Object { $_.DriveLetter })) {
                if (Test-Path ("{0}:\Windows\Panther" -f $v.DriveLetter)) { $winLetter = $v.DriveLetter; break }
                if (Test-Path ("{0}:\`$WINDOWS.~BT\Sources\Panther" -f $v.DriveLetter)) { $winLetter = $v.DriveLetter }
            }
            $logCandidates = @()
            if ($winLetter) {
                $logCandidates += ("{0}:\Windows\Panther\setupact.log" -f $winLetter)
                $logCandidates += ("{0}:\Windows\Panther\UnattendGC\setupact.log" -f $winLetter)
                $logCandidates += ("{0}:\`$WINDOWS.~BT\Sources\Panther\setupact.log" -f $winLetter)
                $logCandidates += ("{0}:\Windows\Setup\Scripts\SetupComplete.log" -f $winLetter)
            } else { $diagNotes += 'no volume with a Windows\Panther or $WINDOWS.~BT tree was found on the system disk' }
            $found = @()
            foreach ($lp in $logCandidates) {
                if (Test-Path $lp) {
                    $found += $lp
                    $tail = Get-Content $lp -Tail 120 -ErrorAction SilentlyContinue
                    $safeName = ($lp -replace '[:\\$]', '_')
                    $tail | Set-Content -Path (Join-Path $diagDir ("tail-{0}.txt" -f $safeName)) -Encoding UTF8
                    $errs = @($tail | Where-Object { $_ -match 'Error|Failed|0x[0-9A-Fa-f]{8}' } | Select-Object -First 5)
                    foreach ($e in $errs) { $diagNotes += ("{0} :: {1}" -f (Split-Path $lp -Leaf), $e.Trim()) }
                }
            }
            Dismount-VHD -Path $sysVhd
            Write-StepResult -Path (Join-Path $ResultsDir 'step-vm2-diagnostics.json') -Step 'offline setup diagnostics (Panther)' -Status 'PASS' `
                -Evidence ("logs found: {0}; notes: {1}" -f ($found -join ', '), ($diagNotes -join ' | ')) `
                -Data @{ logsFound = $found; notes = $diagNotes; session = Get-SessionFacts }
        } catch {
            Write-StepResult -Path (Join-Path $ResultsDir 'step-vm2-diagnostics.json') -Step 'offline setup diagnostics (Panther)' -Status 'FAIL' `
                -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
        }
    }

    $status = if ($readySeen -and $collected -gt 0) { 'PASS' } else { 'FAIL' }
    Write-StepResult -Path (Join-Path $ResultsDir $runFile) -Step 'guest execution + collection (slice 2)' -Status $status `
        -Evidence ("guest ready flag seen: {0}; transport: {1}; {2} result file(s) collected from RESULTS volume; telemetry in vm-telemetry.jsonl" -f $readySeen, $transport, $collected) `
        -Data @{ readySeen = $readySeen; transport = $transport; collectedFiles = $collected; session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir $runFile) -Step 'guest execution + collection (slice 2)' -Status 'FAIL' `
        -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}
exit 0
