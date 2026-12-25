# Companion semantic-agent server (slice 2, WS2). Minimal UIA companion:
# snapshot / invoke / set-value and nothing more. Runs INSIDE the target
# desktop session (same session as the apps it exposes). Transport: TCP
# loopback only (127.0.0.1, default port 47391). Protocol: one JSON object
# per line in, one JSON object per line out.
#   {"op":"snapshot","process":"SimDesktop"}
#   {"op":"set-value","ref":"e3","value":"text"}
#   {"op":"invoke","ref":"e5"}
#   {"op":"shutdown"}
# Snapshot assigns stable refs (e0, e1, ...) valid until the next snapshot.
# Every element record carries name, controlType, automationId, bounding
# rect and the list of supported UIA pattern names. Windows PowerShell 5.1.
param([int]$Port = 47391, [string]$LogFile = '')
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
$script:refs = @{}
$script:seq = 0

function Log-Line([string]$s) {
    if ($LogFile) { Add-Content -Path $LogFile -Value ("{0} {1}" -f (Get-Date).ToString('o'), $s) -Encoding UTF8 }
    Write-Host $s
}
function Get-Patterns($el) {
    $names = @()
    foreach ($p in @([System.Windows.Automation.ValuePattern]::Pattern, [System.Windows.Automation.InvokePattern]::Pattern,
                     [System.Windows.Automation.TogglePattern]::Pattern, [System.Windows.Automation.SelectionItemPattern]::Pattern,
                     [System.Windows.Automation.ExpandCollapsePattern]::Pattern, [System.Windows.Automation.TextPattern]::Pattern,
                     [System.Windows.Automation.ScrollItemPattern]::Pattern)) {
        try { if ($el.GetCurrentPattern($p)) { $names += $p.ProgrammaticName -replace 'PatternIdentifiers\.Pattern$','' -replace '^.*\.','' } } catch {}
        # ProgrammaticName cleanup above is best-effort; fall back to pattern id string
    }
    # Recompute cleanly with explicit names (the loop above can mangle names on PS5.1)
    $clean = @()
    $map = [ordered]@{
        Value = [System.Windows.Automation.ValuePattern]::Pattern
        Invoke = [System.Windows.Automation.InvokePattern]::Pattern
        Toggle = [System.Windows.Automation.TogglePattern]::Pattern
        SelectionItem = [System.Windows.Automation.SelectionItemPattern]::Pattern
        ExpandCollapse = [System.Windows.Automation.ExpandCollapsePattern]::Pattern
        Text = [System.Windows.Automation.TextPattern]::Pattern
    }
    foreach ($k in $map.Keys) { try { if ($el.GetCurrentPattern($map[$k])) { $clean += $k } } catch {} }
    # LegacyIAccessible is probed separately: if its type cannot be resolved
    # in this runtime, only the legacy listing is lost, never the snapshot.
    try {
        $legacyPattern = [System.Windows.Automation.LegacyIAccessiblePattern]::Pattern
        if ($el.GetCurrentPattern($legacyPattern)) { $clean += 'LegacyIAccessible' }
    } catch {}
    return $clean
}
function Walk-Element($el, [int]$depth, [int]$maxDepth, [ref]$count, [int]$maxNodes) {
    if ($null -eq $el -or $count.Value -ge $maxNodes) { return $null }
    $count.Value++
    $ref = "e$($script:seq)"; $script:seq++
    $script:refs[$ref] = $el
    $c = $el.Current
    $rect = $null
    try { $r = $c.BoundingRectangle; if (-not $r.IsEmpty) { $rect = @{ x=[int]$r.X; y=[int]$r.Y; w=[int]$r.Width; h=[int]$r.Height } } } catch {}
    $node = [ordered]@{
        ref = $ref; name = $c.Name
        controlType = ($c.ControlType.ProgrammaticName -replace '^ControlType\.','')
        automationId = $c.AutomationId; className = $c.ClassName
        enabled = $c.IsEnabled; offscreen = $c.IsOffscreen; hasFocus = $c.HasKeyboardFocus
        rect = $rect; patterns = @(Get-Patterns $el); children = @()
    }
    if ($depth -lt $maxDepth) {
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        try {
            $child = $walker.GetFirstChild($el)
            while ($null -ne $child -and $count.Value -lt $maxNodes) {
                $cn = Walk-Element $child ($depth+1) $maxDepth $count $maxNodes
                if ($null -ne $cn) { $node.children = @($node.children) + $cn }
                $child = $walker.GetNextSibling($child)
            }
        } catch {}
    }
    return $node
}
function Do-Snapshot([string]$process) {
    $script:refs = @{}; $script:seq = 0
    $procs = @(Get-Process -Name $process -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return @{ ok=$false; error="process not running: $process" } }
    $pids = @($procs | ForEach-Object { $_.Id })
    $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
    $win = $walker.GetFirstChild($AE::RootElement)
    $windows = @(); $total = 0; $walkError = ''
    while ($null -ne $win) {
        try {
            if ($pids -contains $win.Current.ProcessId) {
                $count = [ref]0
                $tree = Walk-Element $win 0 8 $count 1500
                $total += $count.Value
                $windows += @{ title = $win.Current.Name; processId = $win.Current.ProcessId; elementCount = $count.Value; tree = $tree }
            }
        } catch { $walkError = $_.Exception.Message }
        $win = $walker.GetNextSibling($win)
    }
    if ($windows.Count -eq 0) { return @{ ok=$false; error="no top-level window for process: $process; walkError: $walkError" } }
    return @{ ok=$true; windows=$windows; elementCount=$total }
}
function Handle-Request($req) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    try {
        switch ($req.op) {
            'snapshot' { $resp = Do-Snapshot ([string]$req.process) }
            'set-value' {
                $el = $script:refs[[string]$req.ref]
                if ($null -eq $el) { $resp = @{ ok=$false; error="unknown ref: $($req.ref)" } }
                else {
                    try {
                        $vp = $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                        $vp.SetValue([string]$req.value)
                        $readback = $vp.Current.Value
                        $resp = @{ ok=($readback -eq [string]$req.value); value=$readback; via='ValuePattern' }
                    } catch {
                        # MSAA-bridged elements (e.g. WinForms controls) expose
                        # no ValuePattern; the legacy IAccessible bridge does
                        # carry a writable value for edit fields.
                        try {
                            $lp = $el.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
                            $lp.SetValue([string]$req.value)
                            $readback2 = $lp.Current.Value
                            $resp = @{ ok=($readback2 -eq [string]$req.value); value=$readback2; via='LegacyIAccessible' }
                        } catch { $resp = @{ ok=$false; error="set-value failed: $($_.Exception.Message)" } }
                    }
                }
            }
            'invoke' {
                $el = $script:refs[[string]$req.ref]
                if ($null -eq $el) { $resp = @{ ok=$false; error="unknown ref: $($req.ref)" } }
                else {
                    try {
                        $ip = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
                        $ip.Invoke()
                        $resp = @{ ok=$true; via='InvokePattern' }
                    } catch {
                        try {
                            $lp2 = $el.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
                            $lp2.DoDefaultAction()
                            $resp = @{ ok=$true; via='LegacyIAccessible.DoDefaultAction' }
                        } catch {
                            try { $el.SetFocus(); Start-Sleep -Milliseconds 200; Add-Type -AssemblyName System.Windows.Forms; [System.Windows.Forms.SendKeys]::SendWait(' '); $resp = @{ ok=$true; via='focus+space-fallback' } }
                            catch { $resp = @{ ok=$false; error="invoke failed: $($_.Exception.Message)" } }
                        }
                    }
                }
            }
            'shutdown' { $resp = @{ ok=$true; bye=$true } }
            default { $resp = @{ ok=$false; error="unknown op: $($req.op)" } }
        }
    } catch { $resp = @{ ok=$false; error="exception: $($_.Exception.Message)" } }
    $sw.Stop()
    $resp.latencyMs = [int]$sw.ElapsedMilliseconds
    $resp.op = $req.op
    return $resp
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
Log-Line "companion listening on 127.0.0.1:$Port pid=$PID session=$((Get-Process -Id $PID).SessionId)"
$running = $true
while ($running) {
    $client = $listener.AcceptTcpClient()
    try {
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader($stream)
        $writer = New-Object System.IO.StreamWriter($stream)
        $writer.AutoFlush = $true
        while ($true) {
            $line = $reader.ReadLine()
            if ($null -eq $line) { break }
            if ($line.Trim().Length -eq 0) { continue }
            $req = $line | ConvertFrom-Json
            $resp = Handle-Request $req
            $writer.WriteLine(($resp | ConvertTo-Json -Depth 24 -Compress))
            Log-Line ("op={0} ok={1} latencyMs={2}" -f $resp.op, $resp.ok, $resp.latencyMs)
            if ($resp.bye) { $running = $false; break }
        }
    } catch { Log-Line "client error: $($_.Exception.Message)" }
    finally { $client.Close() }
}
$listener.Stop()
Log-Line 'companion stopped'
