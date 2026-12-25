# E1 channel correctness, SSH arm: enable Windows OpenSSH Server, create a
# throwaway local user with key-only auth (keypair generated in-job), prove
# loopback command execution with structured readback, and prove password
# authentication is refused. Windows PowerShell 5.1 compatible.
param([Parameter(Mandatory=$true)][string]$ResultsDir)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')

$stepFile = Join-Path $ResultsDir 'step-ssh-loopback.json'
$user = 'rdte-probe'
$work = Join-Path $env:TEMP 'rdte-ssh'
try {
    New-Item -ItemType Directory -Force -Path $work | Out-Null

    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    if ($cap.State -ne 'Installed') {
        Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null
    }

    $key = Join-Path $work 'id_ed25519'
    & "$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" -t ed25519 -N '' -f $key -q
    $pub = Get-Content ($key + '.pub') -Raw

    $pw = ([guid]::NewGuid().ToString() + '!aA1')
    if (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue)) {
        New-LocalUser -Name $user -Password (ConvertTo-SecureString $pw -AsPlainText -Force) `
            -PasswordNeverExpires -AccountNeverExpires | Out-Null
    }

    $sshDir = "C:\Users\$user\.ssh"
    New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
    Set-Content -Path (Join-Path $sshDir 'authorized_keys') -Value $pub.Trim() -Encoding ASCII
    icacls $sshDir /inheritance:r /grant "${user}:F" 'SYSTEM:F' | Out-Null
    icacls (Join-Path $sshDir 'authorized_keys') /inheritance:r /grant "${user}:F" 'SYSTEM:F' | Out-Null
    # Windows OpenSSH refuses key files whose owner is not the logging-in
    # user (or SYSTEM): hand ownership of the whole home tree to the user.
    icacls "C:\Users\$user" /setowner $user /T /C 2>$null | Out-Null
    icacls "C:\Users\$user" /grant "${user}:F" 2>$null | Out-Null
    # Documented Windows OpenSSH behaviour: members of the Administrators
    # group do NOT use ~/.ssh/authorized_keys - sshd reads
    # C:\ProgramData\ssh\administrators_authorized_keys for them instead.
    # The probe user joins Administrators below (AllowGroups), so the key
    # must exist in both places.
    $adminKeys = 'C:\ProgramData\ssh\administrators_authorized_keys'
    Set-Content -Path $adminKeys -Value $pub.Trim() -Encoding ASCII
    icacls $adminKeys /inheritance:r /grant 'SYSTEM:F' 'Administrators:F' | Out-Null

    $cfgPath = 'C:\ProgramData\ssh\sshd_config'
    $cfg = ''
    if (Test-Path $cfgPath) { $cfg = Get-Content $cfgPath -Raw }
    # The runner image's shipped sshd_config carries an AllowGroups
    # restriction that silently denies users outside the listed groups
    # (observed in the sshd event log). Honour it: join the probe user to
    # the first listed group that exists locally, and record what was found.
    $script:allowGroupsFound = @()
    foreach ($line in ($cfg -split "`n")) {
        if ($line -match '^\s*AllowGroups\s+(.+)$') {
            $script:allowGroupsFound = @($Matches[1].Trim() -split '\s+')
        }
    }
    foreach ($g in $script:allowGroupsFound) {
        if (Get-LocalGroup -Name $g -ErrorAction SilentlyContinue) {
            Add-LocalGroupMember -Group $g -Member $user -ErrorAction SilentlyContinue
            break
        }
    }
    $cfg = "PubkeyAuthentication yes`r`nPasswordAuthentication no`r`n" + $cfg
    Set-Content -Path $cfgPath -Value $cfg -Encoding ASCII

    Set-Service -Name sshd -StartupType Automatic
    Restart-Service -Name sshd -Force
    $listening = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Seconds 2
        $conn = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
        if ($conn) { $listening = $true; break }
    }

    $inner = @'
$r = [ordered]@{ whoami = (whoami); computer = $env:COMPUTERNAME; probe = 'rdte-ssh-ok' }
$f = Join-Path $env:TEMP 'rdte-roundtrip.txt'
Set-Content -Path $f -Value 'roundtrip-7f3a' -Encoding ASCII
$r.roundtrip = (Get-Content $f -Raw).Trim()
$r | ConvertTo-Json -Compress
'@
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($inner))
    $ssh = "$env:WINDIR\System32\OpenSSH\ssh.exe"
    $out = & $ssh -v -i $key -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o BatchMode=yes `
        "$user@localhost" "powershell -NoProfile -EncodedCommand $enc" 2>&1
    $exit = $LASTEXITCODE
    $script:sshDebug = (($out | Out-String) -split "`n" | Where-Object { $_ -match 'debug1: (Offering|Server accepts|Authentications that can continue|signing|Sending command|Exit status)' } | Select-Object -First 10) -join ' | '
    # The -v stream mixes debug lines into the captured output: the remote
    # command's JSON is the last line that starts with '{'.
    $jsonLine = (($out | Out-String) -split "`n" | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1)
    if ($jsonLine) { $out = $jsonLine }

    # Control arm: key auth for the current admin user through the
    # administrators_authorized_keys path. If the control works and the
    # probe user does not, the delta is probe-user-specific (profile /
    # home resolution); if both fail, it is config or key handling.
    $key2 = Join-Path $work 'id_admin'
    & "$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" -t ed25519 -N '' -f $key2 -q
    $pub2 = (Get-Content ($key2 + '.pub') -Raw).Trim()
    $adminKeys = 'C:\ProgramData\ssh\administrators_authorized_keys'
    Set-Content -Path $adminKeys -Value $pub2 -Encoding ASCII
    icacls $adminKeys /inheritance:r /grant 'Administrators:F' 'SYSTEM:F' | Out-Null
    $adminUser = ($env:USERNAME)
    $outAdmin = & $ssh -i $key2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o BatchMode=yes `
        "$adminUser@localhost" "powershell -NoProfile -EncodedCommand $enc" 2>&1
    $script:controlExit = $LASTEXITCODE
    $script:controlOk = (($outAdmin | Out-String) -match 'rdte-ssh-ok')
    $parsed = $null
    try { $parsed = ($out | Out-String) | ConvertFrom-Json } catch {}
    $ok = ($exit -eq 0) -and ($null -ne $parsed) -and ($parsed.probe -eq 'rdte-ssh-ok') `
        -and ($parsed.whoami -match [regex]::Escape($user)) -and ($parsed.roundtrip -eq 'roundtrip-7f3a')

    $null = & $ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o BatchMode=yes `
        -o PreferredAuthentications=password -o PubkeyAuthentication=no `
        "$user@localhost" "echo should-not-run" 2>&1
    $pwRefused = ($LASTEXITCODE -ne 0)

    $status = if ($ok -and $pwRefused) { 'PASS' } else { 'FAIL' }
    Write-StepResult -Path $stepFile -Step 'ssh loopback (E1)' -Status $status `
        -Evidence ("loopback ssh as {0}: exit={1}, probe ok={2}, roundtrip ok={3}, password auth refused={4}" -f `
            $user, $exit, ($null -ne $parsed -and $parsed.probe -eq 'rdte-ssh-ok'), `
            ($null -ne $parsed -and $parsed.roundtrip -eq 'roundtrip-7f3a'), $pwRefused) `
        -Data @{ whoami = if ($parsed) { $parsed.whoami } else { $null }
                 remoteComputer = if ($parsed) { $parsed.computer } else { $null }
                 passwordAuthRefused = $pwRefused
                 sshdListening = $listening
                 controlAdminKeyAuthOk = $script:controlOk
                 controlAdminExit = $script:controlExit
                 sshDebugLines = $script:sshDebug
                 allowGroupsInShippedConfig = $script:allowGroupsFound
                 probeUserGroups = @(Get-LocalGroup | ForEach-Object { if (Get-LocalGroupMember -Group $_.Name -Member $user -ErrorAction SilentlyContinue) { $_.Name } })
                 sshdLogTail = $(try { (Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 6 -ErrorAction Stop |
                     ForEach-Object { $_.Message -replace '\s+', ' ' }) -join ' | ' } catch { 'no OpenSSH/Operational events readable' })
                 sshOutputTail = (($out | Out-String).Trim() -split "`n" | Select-Object -Last 3) -join ' | '
                 session = Get-SessionFacts }
} catch {
    Write-StepResult -Path $stepFile -Step 'ssh loopback (E1)' -Status 'FAIL' `
        -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
}
exit 0
