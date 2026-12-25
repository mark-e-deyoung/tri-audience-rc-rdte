# Companion remote driver (slice 2, WS2 guest variant). Protocol-only
# client for the companion server: it does NOT start the simulated desktop
# (the guest session already runs it) and it does NOT run in the companion
# server's process. It talks to the server over TCP (directly, through an
# SSH local forward, or inside the guest via a remoting-delivered launch)
# and performs the semantic task: snapshot -> locate input -> set-value ->
# locate Open -> invoke -> snapshot readback. PASS requires the status to
# read "Opened: rdte-marker-42" with structured readback at every step.
# Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string]$ResultsDir,
    [string]$HostAddress = '127.0.0.1',
    [int]$Port = 47391,
    [string]$Transport = 'tcp'
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')
New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null
$marker = 'rdte-marker-42'
$actions = @()
function Add-Action([string]$name, [bool]$ok, [string]$detail, [int]$latencyMs) {
    $script:actions += [ordered]@{ action=$name; ok=$ok; detail=$detail; latencyMs=$latencyMs }
    Write-Host ("companion-remote action {0}: ok={1} {2} ({3} ms)" -f $name, $ok, $detail, $latencyMs)
}
function Send-Companion($obj) {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($HostAddress, $Port)
    $stream = $client.GetStream()
    $writer = New-Object System.IO.StreamWriter($stream); $writer.AutoFlush = $true
    $reader = New-Object System.IO.StreamReader($stream)
    $writer.WriteLine(($obj | ConvertTo-Json -Compress))
    $line = $reader.ReadLine()
    $client.Close()
    if (-not $line) { return $null }
    return ($line | ConvertFrom-Json)
}
function Flatten($node, [int]$depth) {
    if ($null -eq $node) { return @() }
    $out = @([ordered]@{ ref=$node.ref; name=$node.name; controlType=$node.controlType; automationId=$node.automationId; depth=$depth; patterns=@($node.patterns); childCount=@($node.children).Count; nativeWindowHandle=$node.nativeWindowHandle })
    foreach ($ch in @($node.children)) { if ($null -ne $ch) { $out += Flatten $ch ($depth+1) } }
    return $out
}
$statusText = ''
try {
    $snap1 = Send-Companion @{ op='snapshot'; process='SimDesktop' }
    if ($null -eq $snap1) { throw 'no response from companion server (snapshot 1)' }
    Add-Action 'snapshot-1' ([bool]$snap1.ok) ("windows={0} elements={1} error={2}" -f @($snap1.windows).Count, $snap1.elementCount, $snap1.error) ([int]$snap1.latencyMs)
    if (-not $snap1.ok) { throw ("companion snapshot failed: {0}" -f $snap1.error) }
    $flat = @()
    foreach ($w in @($snap1.windows)) { $flat += Flatten $w.tree 0 }
    ($flat | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $ResultsDir 'companion-census-simulated-desktop-guest.json') -Encoding UTF8

    $candidates = @()
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'Value' })
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'LegacyIAccessible' -and $_.ref -notin $candidates.ref })
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'MSAA' -and ($null -eq $_.name -or $_.name -eq '') -and $_.childCount -eq 0 -and $_.ref -notin $candidates.ref })
    $input = $candidates | Select-Object -First 1
    Add-Action 'locate-input' ($null -ne $input) ("candidates={0}; first ref={1} controlType={2} patterns={3}" -f $candidates.Count, $input.ref, $input.controlType, (@($input.patterns) -join ',')) 0

    foreach ($cand in $candidates) {
        $sv = Send-Companion @{ op='set-value'; ref=$cand.ref; value=$marker }
        $okSv = ($null -ne $sv -and [bool]$sv.ok)
        Add-Action 'set-value' $okSv ("ref={0} readback='{1}' via={2} error={3}" -f $cand.ref, $sv.value, $sv.via, $sv.error) ([int]$sv.latencyMs)
        if ($okSv) { break }
    }
    $open = $flat | Where-Object { $_.name -eq 'Open' } | Select-Object -First 1
    Add-Action 'locate-open' ($null -ne $open) ("ref={0} controlType={1} patterns={2}" -f $open.ref, $open.controlType, (@($open.patterns) -join ',')) 0
    if ($open) {
        $iv = Send-Companion @{ op='invoke'; ref=$open.ref }
        Add-Action 'invoke-open' ($null -ne $iv -and [bool]$iv.ok) ("via={0} error={1}" -f $iv.via, $iv.error) ([int]$iv.latencyMs)
    }
    Start-Sleep -Milliseconds 700
    $snap2 = Send-Companion @{ op='snapshot'; process='SimDesktop' }
    $flat2 = @()
    if ($snap2) { foreach ($w in @($snap2.windows)) { $flat2 += Flatten $w.tree 0 } }
    $status = $flat2 | Where-Object { $_.name -match '^Opened:' } | Select-Object -First 1
    if ($status) { $statusText = $status.name }
    Add-Action 'snapshot-readback' ($statusText -eq ("Opened: " + $marker)) ("status='{0}'" -f $statusText) ([int]$snap2.latencyMs)

    $allOk = -not ($actions | Where-Object { -not $_.ok })
    $out = [ordered]@{ harness='companion semantic agent (slice 2, guest variant)'; transport=$Transport; marker=$marker; actions=$actions; allPass=$allOk; session=Get-SessionFacts }
    ($out | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $ResultsDir 'companion-driver-guest.json') -Encoding UTF8
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-task-guest.json') -Step 'companion semantic task (guest, via companion protocol)' `
        -Status $(if ($allOk) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("transport={0}; {1}/{2} companion actions ok; final status='{3}'; see companion-driver-guest.json" -f $Transport, @($actions | Where-Object { $_.ok }).Count, $actions.Count, $statusText) `
        -Data @{ transport = $Transport; session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-task-guest.json') -Step 'companion semantic task (guest, via companion protocol)' `
        -Status 'FAIL' -Evidence ("transport={0}; exception: {1}" -f $Transport, $_.Exception.Message) -Data @{ transport = $Transport; session = Get-SessionFacts }
}
exit 0
