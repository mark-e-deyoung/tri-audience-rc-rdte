# Companion driver (slice 2, WS2). Runs OUTSIDE the companion server
# process and talks to it only through the companion protocol (TCP
# loopback). Task: snapshot the simulated desktop -> locate its input
# field -> set-value(marker) -> locate the Open button -> invoke ->
# snapshot readback of the status element. PASS requires the status to
# read "Opened: <marker>" with structured readback at every step.
# Also re-runs the simulated-desktop census THROUGH the companion and
# writes a comparison record against a direct-census file when given.
# Windows PowerShell 5.1 compatible.
param(
    [Parameter(Mandatory=$true)][string]$ResultsDir,
    [Parameter(Mandatory=$true)][string]$MockExe,
    [int]$Port = 47391,
    [string]$DirectCensusFile = ''
)
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot '..\harness\lib.ps1')
New-Item -ItemType Directory -Force -Path $ResultsDir | Out-Null
$marker = 'rdte-marker-42'
$actions = @()
function Add-Action([string]$name, [bool]$ok, [string]$detail, [int]$latencyMs) {
    $script:actions += [ordered]@{ action=$name; ok=$ok; detail=$detail; latencyMs=$latencyMs }
    Write-Host ("companion action {0}: ok={1} {2} ({3} ms)" -f $name, $ok, $detail, $latencyMs)
}
function Send-Companion($obj) {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect('127.0.0.1', $Port)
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

# Start the simulated desktop (the companion server must already be running).
$mock = Start-Process -FilePath $MockExe -PassThru
Start-Sleep -Seconds 4
try {
    $snap1 = Send-Companion @{ op='snapshot'; process='SimDesktop' }
    if ($null -eq $snap1) { throw 'no response from companion server (snapshot 1)' }
    Add-Action 'snapshot-1' ([bool]$snap1.ok) ("windows={0} elements={1} error={2}" -f @($snap1.windows).Count, $snap1.elementCount, $snap1.error) ([int]$snap1.latencyMs)
    if (-not $snap1.ok) { throw ("companion snapshot failed: {0}" -f $snap1.error) }
    $flat = @()
    foreach ($w in @($snap1.windows)) { $flat += Flatten $w.tree 0 }
    ($flat | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $ResultsDir 'companion-census-simulated-desktop.json') -Encoding UTF8

    # Locate the input field: an element supporting the Value pattern whose
    # name is empty (the slice-1 keyboard pass established the text field is
    # the empty-named tab stop; semantically it is the Value-pattern edit).
    # Input candidates in ladder order: Value-pattern elements, then
    # LegacyIAccessible elements, then MSAA-reachable empty-named LEAF
    # elements (a container panel is also empty-named but has children).
    $candidates = @()
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'Value' })
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'LegacyIAccessible' -and $_.ref -notin $candidates.ref })
    $candidates += @($flat | Where-Object { @($_.patterns) -contains 'MSAA' -and ($null -eq $_.name -or $_.name -eq '') -and $_.childCount -eq 0 -and $_.ref -notin $candidates.ref })
    $input = $candidates | Select-Object -First 1
    Add-Action 'locate-input' ($null -ne $input) ("candidates={0}; first ref={1} controlType={2} patterns={3}" -f $candidates.Count, $input.ref, $input.controlType, (@($input.patterns) -join ',')) 0

    $setOk = $false; $setDetail = ''
    foreach ($cand in $candidates) {
        $sv = Send-Companion @{ op='set-value'; ref=$cand.ref; value=$marker }
        $setOk = ($null -ne $sv -and [bool]$sv.ok)
        $setDetail = "ref=$($cand.ref) readback='$($sv.value)' via=$($sv.via) error=$($sv.error)"
        Add-Action 'set-value' $setOk $setDetail ([int]$sv.latencyMs)
        if ($setOk) { break }
    }
    $open = $flat | Where-Object { $_.name -eq 'Open' } | Select-Object -First 1
    Add-Action 'locate-open' ($null -ne $open) ("ref={0} controlType={1} patterns={2}" -f $open.ref, $open.controlType, (@($open.patterns) -join ',')) 0
    $invOk = $false
    if ($open) {
        $iv = Send-Companion @{ op='invoke'; ref=$open.ref }
        $invOk = ($null -ne $iv -and [bool]$iv.ok)
        Add-Action 'invoke-open' $invOk ("via={0} error={1}" -f $iv.via, $iv.error) ([int]$iv.latencyMs)
    }
    Start-Sleep -Milliseconds 700
    $snap2 = Send-Companion @{ op='snapshot'; process='SimDesktop' }
    $flat2 = @()
    if ($snap2) { foreach ($w in @($snap2.windows)) { $flat2 += Flatten $w.tree 0 } }
    $status = $flat2 | Where-Object { $_.name -match '^Opened:' } | Select-Object -First 1
    $statusText = if ($status) { $status.name } else { '' }
    Add-Action 'snapshot-readback' ($statusText -eq ("Opened: " + $marker)) ("status='{0}'" -f $statusText) ([int]$snap2.latencyMs)

    $allOk = -not ($actions | Where-Object { -not $_.ok })
    $out = [ordered]@{ harness='companion semantic agent (slice 2)'; marker=$marker; actions=$actions; allPass=$allOk; session=Get-SessionFacts }
    ($out | ConvertTo-Json -Depth 8) | Set-Content -Path (Join-Path $ResultsDir 'companion-driver.json') -Encoding UTF8
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-task.json') -Step 'companion semantic task (simulated desktop)' `
        -Status $(if ($allOk) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("{0}/{1} companion actions ok; final status='{2}'; see companion-driver.json" -f @($actions | Where-Object { $_.ok }).Count, $actions.Count, $statusText) `
        -Data @{ session = Get-SessionFacts }

    # Census-through-companion vs direct census comparison.
    $direct = $null
    if ($DirectCensusFile -and (Test-Path $DirectCensusFile)) {
        try { $direct = Get-Content $DirectCensusFile -Raw | ConvertFrom-Json } catch {}
    }
    $compElems = $flat.Count
    $compNamed = @($flat | Where-Object { $_.name -and $_.name.Trim().Length -gt 0 }).Count
    $compDepth = 0; foreach ($f in $flat) { if ($f.depth -gt $compDepth) { $compDepth = $f.depth } }
    $cmp = [ordered]@{
        viaCompanion = @{ elements=$compElems; named=$compNamed; maxDepth=$compDepth }
        direct = $null
    }
    if ($direct) {
        $de = 0; $dn = 0; $dd = 0
        foreach ($w in @($direct.windows)) { $de += $w.elementCount; $dn += $w.namedElements; if ($w.maxDepth -gt $dd) { $dd = $w.maxDepth } }
        $cmp.direct = @{ elements=$de; named=$dn; maxDepth=$dd }
    }
    ($cmp | ConvertTo-Json -Depth 6) | Set-Content -Path (Join-Path $ResultsDir 'companion-census-compare.json') -Encoding UTF8
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-census-compare.json') -Step 'companion census vs direct census (simulated desktop)' `
        -Status $(if ($compElems -gt 0) { 'PASS' } else { 'FAIL' }) `
        -Evidence ("companion: {0} elements, {1} named, depth {2}; direct: {3} elements, {4} named, depth {5}" -f $compElems, $compNamed, $compDepth, $cmp.direct.elements, $cmp.direct.named, $cmp.direct.maxDepth) `
        -Data @{ session = Get-SessionFacts }
} catch {
    Write-StepResult -Path (Join-Path $ResultsDir 'step-companion-task.json') -Step 'companion semantic task (simulated desktop)' `
        -Status 'FAIL' -Evidence ("exception: {0}" -f $_.Exception.Message) -Data @{ session = Get-SessionFacts }
} finally {
    if ($mock) { Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue }
}
exit 0
