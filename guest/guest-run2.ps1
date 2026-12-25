# In-guest harness driver, slice 2. Runs at first logon inside the guest's
# interactive desktop session (launched by the answer file's
# FirstLogonCommands from the payload ISO). Duties, in order:
#   1. Find the writable RESULTS volume; stage harness+companion to C:\rdte.
#   2. Configure the guest NIC (static IP on the host's internal switch).
#   3. Enable in-guest OpenSSH Server (Windows capability) with key-only
#      auth for rdte-admin using the host-generated public key on the
#      payload; record PASS/FAIL (the host falls back to PowerShell Direct
#      for the companion drive if SSH is unavailable).
#   4. Build + launch the simulated desktop; start the companion server.
#   5. Write a ready record (C:\rdte\guest-ready.json + RESULTS copy) and
#      exit, leaving the desktop session, the mock app and the companion
#      server running for the host-side driver. The host shuts the guest
#      down after collection.
# Windows PowerShell 5.1 compatible.
$ErrorActionPreference = 'Continue'

$payloadDir = $PSScriptRoot                      # <drive>:\payload
$work = 'C:\rdte'
New-Item -ItemType Directory -Force -Path $work | Out-Null

$resultsVol = Get-Volume -FileSystemLabel 'RESULTS' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($resultsVol -and $resultsVol.DriveLetter) {
    $resultsDir = ("{0}:\results" -f $resultsVol.DriveLetter)
} else {
    $resultsDir = Join-Path (Split-Path -Parent $payloadDir) 'results'
}
New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null

# Stage everything the session needs onto the system disk (payload ISO is
# read-only; the companion + mock run from C:\rdte).
Copy-Item -Recurse -Force (Join-Path $payloadDir 'harness') (Join-Path $work 'harness')
Copy-Item -Recurse -Force (Join-Path $payloadDir 'companion') (Join-Path $work 'companion')
. (Join-Path $work 'harness\lib.ps1')

Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-session.json') -Step 'guest interactive session (slice 2)' `
    -Status 'PASS' -Evidence ("guest-run2.ps1 executing at first logon; results volume={0}" -f $resultsDir) `
    -Data @{ session = Get-SessionFacts }

# --- 2. Guest NIC: static IP on the internal switch -------------------------
$guestIp = '192.168.250.2'
try {
    $adapter = Get-NetAdapter | Where-Object { $_.Status -ne 'Disabled' -and $_.InterfaceDescription -notmatch 'Loopback' } | Select-Object -First 1
    if ($adapter) {
        Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '169.254.*' } | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
        $existing = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $guestIp -ErrorAction SilentlyContinue
        if (-not $existing) {
            New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $guestIp -PrefixLength 24 -DefaultGateway '192.168.250.1' | Out-Null
        }
        Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses @('1.1.1.1','8.8.8.8') -ErrorAction SilentlyContinue
        Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-network.json') -Step 'guest network (internal switch, static IP)' `
            -Status 'PASS' -Evidence ("adapter '{0}' configured {1}/24 gw 192.168.250.1" -f $adapter.Name, $guestIp) `
            -Data @{ adapter = $adapter.Name; ip = $guestIp; session = Get-SessionFacts }
    } else {
        Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-network.json') -Step 'guest network (internal switch, static IP)' `
            -Status 'FAIL' -Evidence 'no usable network adapter found in guest' -Data @{ session = Get-SessionFacts }
    }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-network.json') -Step 'guest network (internal switch, static IP)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

# --- 3. OpenSSH Server in the guest (key-only, host-generated key) ----------
$sshReady = $false
try {
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    if ($cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null }
    $capAfter = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    $pubFile = Join-Path $payloadDir 'ssh\rdte-guest.pub'
    if ($capAfter.State -eq 'Installed' -and (Test-Path $pubFile)) {
        $pub = (Get-Content $pubFile -Raw).Trim()
        $adminKeys = 'C:\ProgramData\ssh\administrators_authorized_keys'
        Set-Content -Path $adminKeys -Value $pub -Encoding ASCII
        icacls $adminKeys /inheritance:r /grant 'SYSTEM:F' 'Administrators:F' | Out-Null
        $cfgPath = 'C:\ProgramData\ssh\sshd_config'
        $cfg = ''
        if (Test-Path $cfgPath) { $cfg = Get-Content $cfgPath -Raw }
        $cfg = "PubkeyAuthentication yes`r`nPasswordAuthentication no`r`n" + $cfg
        Set-Content -Path $cfgPath -Value $cfg -Encoding ASCII
        Set-Service -Name sshd -StartupType Automatic
        Start-Service sshd -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
        $svc = Get-Service sshd -ErrorAction SilentlyContinue
        $listen = [bool](Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue)
        $sshReady = ($svc -and $svc.Status -eq 'Running' -and $listen)
        Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-sshd.json') -Step 'guest OpenSSH Server (key-only)' `
            -Status $(if ($sshReady) { 'PASS' } else { 'FAIL' }) `
            -Evidence ("capability state={0}; sshd status={1}; listening on 22={2}; key from payload installed for administrators group" -f $capAfter.State, $(if ($svc) { $svc.Status } else { 'absent' }), $listen) `
            -Data @{ session = Get-SessionFacts }
    } else {
        Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-sshd.json') -Step 'guest OpenSSH Server (key-only)' `
            -Status 'FAIL' -Evidence ("capability state={0}; public key on payload present={1}" -f $capAfter.State, (Test-Path $pubFile)) `
            -Data @{ session = Get-SessionFacts }
    }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-sshd.json') -Step 'guest OpenSSH Server (key-only)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

# --- 4. Simulated desktop + companion server --------------------------------
$mockExe = Join-Path $work 'SimDesktop.exe'
try {
    $csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    & $csc /nologo /target:winexe /out:$mockExe /r:System.Windows.Forms.dll /r:System.Drawing.dll `
        (Join-Path $work 'harness\mock\SimDesktop.cs') | Out-Null
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-mock-build.json') -Step 'simulated desktop build (guest, slice 2)' `
        -Status $(if (Test-Path $mockExe) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("csc exit={0}; exe present={1}" -f $LASTEXITCODE, (Test-Path $mockExe)) -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-mock-build.json') -Step 'simulated desktop build (guest, slice 2)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}

$companionUp = $false
if (Test-Path $mockExe) {
    $mockProc = Start-Process -FilePath $mockExe -PassThru
    Start-Sleep -Seconds 4
    $log = Join-Path $resultsDir 'companion-server-guest.log'
    $srv = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File', (Join-Path $work 'companion\companion-server.ps1'), '-LogFile', $log) -PassThru
    Start-Sleep -Seconds 5
    try {
        $probe = New-Object System.Net.Sockets.TcpClient
        $probe.Connect('127.0.0.1', 47391)
        $companionUp = $probe.Connected
        $probe.Close()
    } catch {}
    Write-StepResult -Path (Join-Path $resultsDir 'step-guest2-companion-ready.json') -Step 'companion server up (guest)' `
        -Status $(if ($companionUp) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("mock pid={0}; companion pid={1}; loopback probe on 47391 connected={2}" -f $mockProc.Id, $srv.Id, $companionUp) `
        -Data @{ session = Get-SessionFacts }
}

# --- 5. Ready record ---------------------------------------------------------
$ready = [ordered]@{
    ready = $true
    at = (Get-Date).ToString('o')
    ip = $guestIp
    sshReady = $sshReady
    companionUp = $companionUp
    companionPort = 47391
    resultsDir = $resultsDir
    session = Get-SessionFacts
}
($ready | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $work 'guest-ready.json') -Encoding UTF8
($ready | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $resultsDir 'guest-ready.json') -Encoding UTF8
exit 0
